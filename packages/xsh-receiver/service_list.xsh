##! Inner service listing for an already migrated receiver database.
use maintenance
use transport

## Persisted service lifecycle.
export enum Lifecycle: Str { Continuous = "continuous", Finite = "finite" }
## Persisted probe result state.
export enum ProbeStatus: Str { Up = "ok", Degraded = "degraded", Down = "down" }
type Row = {name: Str, host_ids: Str, health_url: Str?, unit: Str?, expected_producers: Int?, lifecycle: Lifecycle, created_at_ms: Int, payload: Str?}
## Stored service probe result.
export type HealthRow = {status: ProbeStatus, http_status: Int?, latency_ms: Int, at_ms: Int, checks: Str, reason: Str?}

## Normalize stored JSON values.
export pure encoded_json(text: Str) -> Result[Str, Error] {
  json.encode(json.decode(text)?)
}

## Render the current probe state.
export proc health(db: SqliteDb, name: Str, health_url: Str?, lifecycle: Lifecycle) -> Result[Str, Error] {
  guard health_url != null else {
    return Ok(if lifecycle == .Finite { r"""{"status":"unprobed"}""" } else { r"""{"status":"missing"}""" })
  }
  let found = sqlite.rows(db, "SELECT status, http_status, latency_ms, at_ms, checks, reason FROM service_probe_results WHERE service = ?", [name])?.require(List[HealthRow])?
  return Ok(r"""{"status":"unprobed"}""") when found.is_empty()
  let item = found[0]
  let status = json.encode(item.status)?
  let http = json.encode(item.http_status)?
  let checks = encoded_json(item.checks)?
  let reason = json.encode(item.reason)?
  Ok(f"""{{"status":{status},"httpStatus":{http},"ms":{item.latency_ms},"atMs":{item.at_ms},"checks":{checks},"reason":{reason}}}""")
}

proc render(db: SqliteDb, row: Row, fallback: Bool) -> Result[Str, Error] {
  let name = json.encode(row.name)?
  let hosts = encoded_json(row.host_ids)?
  let url = json.encode(row.health_url)?
  let unit = json.encode(row.unit)?
  let expected = if let value = row.expected_producers { f""",\"expectedProducers\":{value}""" } else { "" }
  let lifecycle = if row.lifecycle == .Finite { ",\"lifecycle\":\"finite\"" } else { "" }
  let probe = health(db, row.name, row.health_url, row.lifecycle)?
  let deployment = if fallback { r"""{"status":"unavailable"}""" } else if let payload = row.payload {
    if let Ok(value) = encoded_json(payload) { f"""{{"status":"available","deployment":{value},"versions":[]}}""" } else { r"""{"status":"unavailable"}""" }
  } else { r"""{"status":"none"}""" }
  Ok(f"""{{"name":{name},"hostIds":{hosts},"healthUrl":{url},"unit":{unit}{expected}{lifecycle},"createdAtMs":{row.created_at_ms},"latestDeployment":{deployment},"health":{probe}}}""")
}

proc listing(db: SqliteDb, now_ms: Int, fallback: Bool) -> Result[Str, Error] {
  # Bounded pages avoid the runtime's 16 MiB per-query materialization cap.
  let sql = if fallback {
    "SELECT name, host_ids, health_url, unit, expected_producers, lifecycle, created_at_ms, NULL AS payload FROM services WHERE (? IS NULL OR name > ?) ORDER BY name LIMIT 128"
  } else {
    "SELECT name, host_ids, health_url, unit, expected_producers, lifecycle, created_at_ms, (SELECT payload FROM service_deployments WHERE service = services.name AND at_ms >= ? ORDER BY at_ms DESC, rowid DESC LIMIT 1) AS payload FROM services WHERE (? IS NULL OR name > ?) ORDER BY name LIMIT 128"
  }
  var last: Str? = null
  let services: List[Str] = collect {
    while true {
      let raw = if fallback { sqlite.rows(db, sql, [last, last])? } else { sqlite.rows(db, sql, [now_ms - 2592000000, last, last])? }
      let rows = raw.require(List[Row])?
      for row in rows { yield render(db, row, fallback)? }
      break when rows.len() < 128
      last = rows[-1].name
    }
  }
  Ok(f"""{{"services":[{services.join(",")}]}}""")
}

## Handle the service list using a caller-opened connection; query parameters are ignored.
export proc response_open(db: SqliteDb, target: Str, now_ms: Int) -> Result[transport.Response, Error] {
  fail "unsupported service list target" unless target.split("?")[0] == "/api/v1/services"
  fail "clock outside safe integer range" if now_ms < -9007196662740991 or now_ms > 9007199254740991
  # Keep all ordered pages on the same snapshot while another writer runs.
  let _ = db.execute("BEGIN")?
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, false)?
  let primary = listing(db, now_ms, false)
  let result = if let Ok(body) = primary { Ok(body) } else { listing(db, now_ms, true) }
  let status = if result is Ok(_) { 200 } else { 500 }
  let body = if let Ok(value) = result { value } else { r"""{"error":{"code":"internal","message":"internal error"}}""" }
  Ok(transport.Response(status:, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null))
}

## Handle only GET /api/v1/services after gateway authentication. Query parameters are ignored.
export proc response(database: Path, target: Str, now_ms: Int) -> Result[transport.Response, Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    response_open(db, target, now_ms)?
  }?
}
