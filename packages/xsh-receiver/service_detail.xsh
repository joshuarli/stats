##! Read deployment markers and probe transitions after gateway authentication.
use transport

type Service = {name: Str, host_ids: Str, health_url: Str?, lifecycle: Str}
type Probe = {checks: Str}
type Marker = {row_id: Int, at_ms: Int, marker_id: Str, host_ids: Str, payload: Str}
type Transition = {at_ms: Int, status: Str, http_status: Int?, reason: Str?}

pure reply(status: Int, body: Str) -> transport.Response {
  transport.Response(status:, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null)
}

proc service_exists(db: SqliteDb, name: Str) -> Result[Bool, Error] {
  let rows = sqlite.rows(db, "SELECT * FROM services WHERE name = ?", [name])?.require(List[Service])?
  return Ok(false) when rows.is_empty()
  let row = rows[0]
  # readService parses these before either route checks the query.
  let _ = json.decode(row.host_ids)?
  if row.health_url != null {
    let probes = sqlite.rows(db, "SELECT * FROM service_probe_results WHERE service = ?", [name])?.require(List[Probe])?
    if !probes.is_empty() { let _ = json.decode(probes[0].checks)? }
  }
  Ok(true)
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
      let id = if "id" in object { f"\"deploymentId\":{json.encode(object.get("id")?)?}," } else { "" }
      values += [value]
      markers += [f"{{{id}\"markerId\":{json.encode(row.marker_id)?},\"hostIds\":{hosts}}}"]
    }
    count += rows.len()
    break when rows.len() < limit
    last_time = rows[-1].at_ms
    last_id = rows[-1].row_id
  }
  let service = json.encode(name)?
  Ok(f"{{\"projectId\":{service},\"worker\":{service},\"enabled\":true,\"sync\":null,\"versions\":[],\"deployments\":[{values.join(",")}],\"markers\":[{markers.join(",")}]}}")
}

proc transitions(db: SqliteDb, name: Str) -> Result[Str, Error] {
  let rows = sqlite.rows(db, "SELECT at_ms, status, http_status, reason FROM service_probe_transitions WHERE service = ? ORDER BY at_ms DESC LIMIT 200", [name])?.require(List[Transition])?
  let items = collect {
    for row in rows {
      yield f"{{\"atMs\":{row.at_ms},\"status\":{json.encode(row.status)?},\"httpStatus\":{json.encode(row.http_status)?},\"reason\":{json.encode(row.reason)?}}}"
    }
  }
  Ok(f"{{\"service\":{json.encode(name)?},\"retentionMs\":604800000,\"limit\":200,\"transitions\":[{items.join(",")}]}}")
}

proc inner(db: SqliteDb, name: Str, is_deployments: Bool, has_params: Bool, now_ms: Int) -> Result[transport.Response, Error] {
  guard service_exists(db, name) else { return Ok(reply(404, r"""{"error":{"code":"not_found","message":"service not found"}}""")) }
  if has_params {
    let message = if is_deployments { "unexpected query parameters" } else { "the transitions read takes no parameters" }
    return Ok(reply(400, f"{{\"error\":{{\"code\":\"invalid_request\",\"message\":{json.encode(message)?}}}}}"))
  }
  let body = if is_deployments { deployments(db, name, now_ms)? } else { transitions(db, name)? }
  Ok(reply(200, body))
}

## Handle the matched full canonical GET target; the caller owns authentication and dispatch.
export proc response(database: Path, target: Str, now_ms: Int) -> Result[transport.Response, Error] {
  let url = net.parse_url(f"http://127.0.0.1{target}")?
  let parts = url.path.split("/")
  fail "unsupported service detail target" unless parts.len() >= 6 and parts[0] == "" and parts[1] == "api" and parts[2] == "v1" and parts[3] == "services" and rx"\A[A-Za-z0-9:_-]+\z".matches(parts[4])
  let is_deployments = parts.len() == 6 and parts[5] == "deployments"
  let is_transitions = parts.len() == 7 and parts[5] == "health" and parts[6] == "transitions"
  fail "unsupported service detail target" unless is_deployments or is_transitions
  fail "clock outside safe integer range" when now_ms < -9007199254740991 or now_ms > 9007199254740991
  with db = sqlite.open(database, mode: .ReadOnly)? {
    db.begin()
    defer { if db.in_transaction() { db.rollback() } }
    let result = inner(db, parts[4], is_deployments, !url.params.is_empty(), now_ms)
    if let Ok(value) = result { value } else { reply(500, r"""{"error":{"code":"internal","message":"internal error"}}""") }
  }?
}
