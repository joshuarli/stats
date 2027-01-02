##! Read service details, health history, deployment markers and probe transitions.
use transport
use service_list

type Service = {name: Str, host_ids: Str, health_url: Str?, unit: Str?, expected_producers: Int?, lifecycle: service_list.Lifecycle, created_at_ms: Int}
type Probe = {checks: Str, status: service_list.ProbeStatus}
type HealthRow = {status: service_list.ProbeStatus, http_status: Int?, latency_ms: Int, at_ms: Int, checks: Str, reason: Str?}
type Marker = {row_id: Int, at_ms: Int, marker_id: Str, host_ids: Str, payload: Str}
type Transition = {at_ms: Int, status: service_list.ProbeStatus, http_status: Int?, reason: Str?}
type MetricRow = {metric: Str, at_ms: Int, value: Any}
type QueryParam = {key: Str, value: Str}
type HealthWindow = {from_ms: Int, to_ms: Int, step_ms: Int, hourly: Bool}
type Bar = {at_ms: Int, probes: Int, up: Int, ms_sum: Float, ms_count: Int}
enum Mode { Detail, Deployments, Transitions, Health }

pure reply(status: Int, body: Str) -> transport.Response {
  transport.Response(status:, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null)
}

pure encoded_json(text: Str) -> Result[Str, Error] {
  json.encode(json.decode(text)?)
}

proc service_row(db: SqliteDb, name: Str) -> Result[Service?, Error] {
  let rows = sqlite.rows(db, "SELECT name, host_ids, health_url, unit, expected_producers, lifecycle, created_at_ms FROM services WHERE name = ?", [name])?.require(List[Service])?
  return Ok(null) when rows.is_empty()
  Ok(rows[0])
}

proc service_exists(db: SqliteDb, name: Str) -> Result[Bool, Error] {
  guard let row = service_row(db, name)? else { return Ok(false) }
  # readService parses these before any route checks the query.
  let _ = json.decode(row.host_ids)?
  if row.health_url != null {
    let probes = sqlite.rows(db, "SELECT checks, status FROM service_probe_results WHERE service = ?", [name])?.require(List[Probe])?
    if !probes.is_empty() { let _ = json.decode(probes[0].checks)? }
  }
  Ok(true)
}

proc health_json(db: SqliteDb, row: Service) -> Result[Str, Error] {
  guard row.health_url != null else {
    return Ok(if row.lifecycle == .Finite { r"""{"status":"unprobed"}""" } else { r"""{"status":"missing"}""" })
  }
  let found = sqlite.rows(db, "SELECT status, http_status, latency_ms, at_ms, checks, reason FROM service_probe_results WHERE service = ?", [row.name])?.require(List[HealthRow])?
  return Ok(r"""{"status":"unprobed"}""") when found.is_empty()
  let item = found[0]
  let status = json.encode(item.status)?
  let http = json.encode(item.http_status)?
  let checks = encoded_json(item.checks)?
  let reason = json.encode(item.reason)?
  Ok(f"""{{"status":{status},"httpStatus":{http},"ms":{item.latency_ms},"atMs":{item.at_ms},"checks":{checks},"reason":{reason}}}""")
}

proc detail(db: SqliteDb, row: Service) -> Result[Str, Error] {
  let name = json.encode(row.name)?
  let hosts = encoded_json(row.host_ids)?
  let url = json.encode(row.health_url)?
  let unit = json.encode(row.unit)?
  let expected = if let value = row.expected_producers { f",\"expectedProducers\":{value}" } else { "" }
  let lifecycle = if row.lifecycle == .Finite { ",\"lifecycle\":\"finite\"" } else { "" }
  let probe = health_json(db, row)?
  Ok(f"{{\"name\":{name},\"hostIds\":{hosts},\"healthUrl\":{url},\"unit\":{unit}{expected}{lifecycle},\"createdAtMs\":{row.created_at_ms},\"health\":{probe}}}")
}

proc deployments(db: SqliteDb, name: Str, now_ms: Int) -> Result[Str, Error] {
  # Node uses Number arithmetic for the cutoff. Page on the complete ordering,
  # not OFFSET, so each query stays bounded while retaining rowid tie order.
  let cutoff = (now_ms.float() - 2592000000.0).floor()?
  var last_time: Int? = null
  var last_id: Int? = null
  var count = 0
  var values = []
  var markers = []
  while count < 1000 {
    let limit = if 1000 - count < 32 { 1000 - count } else { 32 }
    let rows = sqlite.rows(db, "SELECT rowid AS row_id, at_ms, marker_id, host_ids, payload FROM service_deployments WHERE service = ? AND at_ms >= ? AND (? IS NULL OR at_ms < ? OR (at_ms = ? AND rowid < ?)) ORDER BY at_ms DESC, rowid DESC LIMIT ?", [name, cutoff, last_time, last_time, last_time, last_id, limit])?.require(List[Marker])?
    for row in rows {
      let payload = json.decode(row.payload)?
      let value = json.encode(payload)?
      fail "null deployment" when value == "null"
      let hosts = json.encode(json.decode(row.host_ids)?)?
      let object = payload.require(Map[Any]) ?? {}
      let id = if "id" in object { f""""deploymentId":{json.encode(object.get("id")?)?},""" } else { "" }
      values += [value]
      markers += [f"""{{{id}"markerId":{json.encode(row.marker_id)?},"hostIds":{hosts}}}"""]
    }
    count += rows.len()
    break when rows.len() < limit
    last_time = rows[-1].at_ms
    last_id = rows[-1].row_id
  }
  let service = json.encode(name)?
  Ok(f"""{{"projectId":{service},"worker":{service},"enabled":true,"sync":null,"versions":[],"deployments":[{values.join(",")}],"markers":[{markers.join(",")}]}}""")
}

proc transitions(db: SqliteDb, name: Str) -> Result[Str, Error] {
  let rows = sqlite.rows(db, "SELECT at_ms, status, http_status, reason FROM service_probe_transitions WHERE service = ? ORDER BY at_ms DESC LIMIT 200", [name])?.require(List[Transition])?
  let items = collect {
    for row in rows {
      yield f"""{{"atMs":{row.at_ms},"status":{json.encode(row.status)?},"httpStatus":{json.encode(row.http_status)?},"reason":{json.encode(row.reason)?}}}"""
    }
  }
  Ok(f"""{{"service":{json.encode(name)?},"retentionMs":604800000,"limit":200,"transitions":[{items.join(",")}]}}""")
}

pure query_params(target: Str) -> List[QueryParam] {
  let pieces = target.split("?")
  guard pieces.len() > 1 else { return [] }
  var params: List[QueryParam] = []
  for item in pieces[1..].join("?").split("&") {
    continue when item == ""
    let pair = item.split("=")
    let raw_key = pair[0]
    let raw_value = pair[1..].join("=")
    let key = raw_key.percent_decode(plus_as_space: true) ?? raw_key
    let value = raw_value.percent_decode(plus_as_space: true) ?? raw_value
    params += [QueryParam(key:, value:)]
  }
  params
}

pure hex_value(text: Str, base: Int, limit: Int) -> Int? {
  let digits = "0123456789abcdef"
  var value = 0
  for index in range(text.byte_len()) {
    let char = text[index..index + 1].lower()
    guard let at = digits.find(char) else { return null }
    guard at < base else { return null }
    guard value <= (limit - at) / base else { return null }
    value = value * base + at
  }
  value
}

# Number() conversion restricted to values that pass Number.isSafeInteger.
pure query_number(text: Str) -> Int? {
  let trimmed = text.trim()
  if trimmed == "" { return 0 }
  if rx"\A0[xX][0-9a-fA-F]+\z".matches(trimmed) { return hex_value(trimmed[2..], 16, 9007199254740991) }
  if rx"\A0[bB][01]+\z".matches(trimmed) { return hex_value(trimmed[2..], 2, 9007199254740991) }
  if rx"\A0[oO][0-7]+\z".matches(trimmed) { return hex_value(trimmed[2..], 8, 9007199254740991) }
  guard rx"\A[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z".matches(trimmed) else { return null }
  let number = trimmed as Float
  guard number >= -9007199254740991.0 and number <= 9007199254740991.0 else { return null }
  guard let whole = number.floor() else { return null }
  guard whole.float() == number else { return null }
  whole
}

pure health_window(target: Str, now_ms: Int) -> Result[HealthWindow?, Error] {
  var from_text: Str? = null
  var to_text: Str? = null
  for param in query_params(target) {
    if param.key == "fromMs" {
      guard from_text == null else { return Ok(null) }
      from_text = param.value
    } else if param.key == "toMs" {
      guard to_text == null else { return Ok(null) }
      to_text = param.value
    } else {
      return Ok(null)
    }
  }
  guard from_text != null and to_text != null else { return Ok(null) }
  guard let from = query_number(from_text) else { return Ok(null) }
  guard let to = query_number(to_text) else { return Ok(null) }
  let oldest = now_ms - 2592000000
  let hourly_boundary = now_ms - 604800000
  let from_ms = if from > oldest { from } else { oldest }
  let to_ms = if to < now_ms { to } else { now_ms }
  if from_ms >= to_ms { return Ok(null) }
  let hourly = from_ms < hourly_boundary
  let unit = if hourly { 3600000 } else { 300000 }
  guard let ratio = ((to_ms - from_ms).float() / 60.0 / unit.float()).ceil() else { return Ok(null) }
  var step = (if ratio < 1 { 1 } else { ratio }) * unit
  while true {
    guard let floored = (from_ms.float() / step.float()).floor() else { return Ok(null) }
    guard let bars = ((to_ms - floored * step).float() / step.float()).ceil() else { return Ok(null) }
    break when bars <= 60
    step += unit
  }
  guard let start = (from_ms.float() / step.float()).floor() else { return Ok(null) }
  Ok(HealthWindow(from_ms: start * step, to_ms:, step_ms: step, hourly:))
}

pure numeric(value: Any) -> Result[Float, Error] {
  if let Ok(integer) = value.require(Int) { return Ok(integer.float()) }
  Ok(value.require(Float)?)
}

pure number_json(value: Float) -> Result[Str, Error] {
  let whole = value.floor()?
  if whole.float() == value and whole >= -9007199254740991 and whole <= 9007199254740991 {
    return Ok(f"{whole}")
  }
  Ok(f"{value}")
}

proc health_history(db: SqliteDb, name: Str, window: HealthWindow) -> Result[Str, Error] {
  let table = if window.hourly { "project_hours" } else { "project_samples" }
  let column = if window.hourly { "hour_ms" } else { "bucket_ms" }
  let query = f"SELECT metric, {column} AS at_ms, value FROM {table} WHERE project = ? AND metric IN (?, ?) AND {column} >= ? AND {column} < ?"
  let rows = sqlite.rows(db, query, [f"service:{name}", "probe.health.up", "probe.health.ms", window.from_ms, window.to_ms])?.require(List[MetricRow])?
  let count = ((window.to_ms - window.from_ms).float() / window.step_ms.float()).ceil()?
  var bars: List[Bar] = []
  for index in range(count) {
    bars += [Bar(at_ms: window.from_ms + index * window.step_ms, probes: 0, up: 0, ms_sum: 0.0, ms_count: 0)]
  }
  for row in rows {
    let index = (row.at_ms - window.from_ms) / window.step_ms
    continue when index < 0 or index >= bars.len()
    let bar = bars[index]
    let value = numeric(row.value)?
    if row.metric.ends_with(".up") {
      bars[index] = Bar(at_ms: bar.at_ms, probes: bar.probes + 1, up: if value > 0.0 { bar.up + 1 } else { bar.up }, ms_sum: bar.ms_sum, ms_count: bar.ms_count)
    } else {
      bars[index] = Bar(at_ms: bar.at_ms, probes: bar.probes, up: bar.up, ms_sum: bar.ms_sum + value, ms_count: bar.ms_count + 1)
    }
  }
  let items = collect {
    for bar in bars {
      let mean = if bar.ms_count == 0 { "null" } else { number_json(bar.ms_sum / bar.ms_count.float())? }
      yield f"""{{"atMs":{bar.at_ms},"probes":{bar.probes},"up":{bar.up},"meanMs":{mean}}}"""
    }
  }
  Ok(f"""{{"service":{json.encode(name)?},"fromMs":{window.from_ms},"toMs":{window.to_ms},"stepMs":{window.step_ms},"bars":[{items.join(",")}]}}""")
}

proc inner(db: SqliteDb, name: Str, mode: Mode, target: Str, now_ms: Int) -> Result[transport.Response, Error] {
  guard service_exists(db, name) else { return Ok(reply(404, r"""{"error":{"code":"not_found","message":"service not found"}}""")) }
  if mode == .Detail {
    guard let row = service_row(db, name)? else { return Ok(reply(404, r"""{"error":{"code":"not_found","message":"service not found"}}""")) }
    return Ok(reply(200, detail(db, row)?))
  }
  if mode == .Health {
    guard let window = health_window(target, now_ms)? else {
      return Ok(reply(400, r"""{"error":{"code":"invalid_request","message":"fromMs and toMs must be epoch milliseconds with fromMs before toMs inside retention"}}"""))
    }
    return Ok(reply(200, health_history(db, name, window)?))
  }
  if !query_params(target).is_empty() {
    let message = if mode == .Deployments { "unexpected query parameters" } else { "the transitions read takes no parameters" }
    return Ok(reply(400, f"""{{"error":{{"code":"invalid_request","message":{json.encode(message)?}}}}}"""))
  }
  let body = if mode == .Deployments { deployments(db, name, now_ms)? } else { transitions(db, name)? }
  Ok(reply(200, body))
}

## Match the canonical path without the query string.
export pure matches(path: Str) -> Bool {
  rx"\A/api/v1/services/[A-Za-z0-9:_-]+(?:/(?:deployments|health/transitions|health))?\z".matches(path)
}

## Handle the matched full canonical GET target; the caller owns authentication and dispatch.
export proc response(database: Path, target: Str, now_ms: Int) -> Result[transport.Response, Error] {
  let path = target.split("?")[0]
  fail "unsupported service detail target" unless matches(path)
  let parts = path.split("/")
  let name = parts[4]
  let mode = if parts.len() == 5 { Detail } else if parts[5] == "deployments" { Deployments } else if parts[5] == "health" {
    if parts.len() == 6 { Health } else { Transitions }
  } else { fail "unsupported service detail target" }
  fail "clock outside safe integer range" when now_ms < -9007199254740991 or now_ms > 9007199254740991
  with db = sqlite.open(database, mode: .ReadOnly)? {
    db.begin()
    defer { if db.in_transaction() { db.rollback() } }
    let result = inner(db, name, mode, target, now_ms)
    if let Ok(value) = result { value } else { reply(500, r"""{"error":{"code":"internal","message":"internal error"}}""") }
  }?
}
