##! Service definitions, credentials, deployment markers, and marker history.
use host_admin
use maintenance
use transport

const MAX_MARKER_BODY_BYTES = 8192
const MAX_SERVICE_BODY_BYTES = 8192
const MAX_SERVICE_HOSTS = 64
const MAX_LISTED_HOSTS = 200
const MAX_EXPECTED_PRODUCERS = 256
const MAX_HEALTH_URL_LENGTH = 2048
const MAX_MARKER_MESSAGE_LENGTH = 1000
const MARKERS_LISTED = 1000
const MARKER_FUTURE_SKEW_MS = 300000
const DEPLOYMENT_RETENTION_MS = 2592000000
const HOST_LIST_RULE = "hostIds must be 1-200 distinct host ids, of which at most 64 are not retired"
const HEALTH_URL_RULE = "healthUrl must be an https URL, or an http URL on the tailnet or loopback, without credentials or fragment"
const FINITE_PRODUCERS_RULE = "a finite service ends by design, so it cannot have expectedProducers; clear it with null"
const RUNTIME_METRICS_SERVICE = "stats-infra"
const HOST_ID = rx"\Ah_[0-9a-f]{32}\z"
const SERVICE_NAME = rx"\A[a-z][a-z0-9-]{0,31}\z"
const UNIT = rx"\A[A-Za-z0-9][A-Za-z0-9._@-]{0,127}\z"
const MARKER_ID = rx"\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z"
const MARKER_VERSION = rx"\A[A-Za-z0-9][A-Za-z0-9._:+-]{0,127}\z"
const BEARER = rx"\ABearer (nft_[A-Za-z0-9_-]{43})\z"

# Parsed service definition for create and update.
type Definition = {name: Str, hostIds: List[Str], healthUrl: Str?, unit: Str?, expectedProducers: Int?, lifecycle: Str}
type Update = {hostIds: List[Str]?, has_health: Bool, healthUrl: Str?, has_unit: Bool, unit: Str?, has_expected: Bool, expectedProducers: Int?, has_lifecycle: Bool, lifecycle: Str?}
type MarkerRequest = {markerId: Str, version: Str, message: Str?, hostIds: List[Str], atMs: Int?}
type ServiceRow = {name: Str, token_hash: Str, ingest_token_hash: Str?, host_ids: Str, health_url: Str?, unit: Str?, expected_producers: Int?, lifecycle: Str, created_at_ms: Int}
type HostState = {revoked_at_ms: Int?, retired_at_ms: Int?}
type MarkerRow = {marker_id: Str, host_ids: Str, payload: Str}
type Present = {present: Int}

pure refused(status: Int, code: Str, message: Str) -> Error {
  host_admin.AdminError.Refused(status:, code:, message:)
}

pure response(status: Int, body: Str) -> transport.Response {
  transport.Response(status:, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null)
}

## Render one JSON error body with the code and message the contract uses.
export pure failure(status: Int, code: Str, message: Str) -> transport.Response {
  response(status, f"{{\"error\":{{\"code\":{json.encode(code)?},\"message\":{json.encode(message)?}}}}}")
}

# Whether every key in a decoded JSON object is allowed.
pure exact_object(value: Any, allowed: List[Str]) -> Map[Any]? {
  guard let row = value.require(Map[Any]) else { return null }
  for key in row.keys() {
    if !(key in allowed) { return null }
  }
  row
}

pure host_id_list(value: Any, limit: Int) -> List[Str]? {
  guard let raw = value.require(List[Any]) else { return null }
  if raw.len() < 1 or raw.len() > limit { return null }
  var ids: List[Str] = []
  for item in raw {
    guard let text = item.require(Str) else { return null }
    if !HOST_ID.matches(text) or text in ids { return null }
    ids += [text]
  }
  ids |> sort()
}

## Validate a health URL against the https, tailnet, and loopback rule.
export pure health_url(value: Any) -> Str? {
  if value == null { return null }
  guard let text = value.require(Str) else { return null }
  if host_admin.utf16_len(text) > MAX_HEALTH_URL_LENGTH { return null }
  match net.parse_url(text) {
    Err(_) => null,
    Ok(url) => {
      if url.username != "" or url.password != "" { return null }
      if let fragment = url.fragment {
        if fragment != "" { return null }
      }
      let host = url.host ?? ""
      var name = host
      if host.starts_with("[") {
        if let end = host.find("]") { name = host[0..end + 1] }
      } else {
        name = host.split(":")[0]
      }
      let lower = name.lower()
      let loopback = lower == "127.0.0.1" or lower == "[::1]" or lower == "localhost"
      let tailnet = url.scheme == "http" and (lower.ends_with(".ts.net") or loopback)
      if url.scheme == "https" or tailnet { text } else { null }
    }
  }
}

pure expected_producers(value: Any) -> Int? {
  if value == null { return null }
  if let Ok(integer) = value.require(Int) {
    return integer when integer >= 1 and integer <= MAX_EXPECTED_PRODUCERS
    return null
  }
  if let Ok(decimal) = value.require(Float) {
    guard let whole = decimal.floor() else { return null }
    if whole.float() != decimal or whole < 1 or whole > MAX_EXPECTED_PRODUCERS { return null }
    return whole
  }
  null
}

pure pure_string(value: Any, pattern: Regex) -> Bool {
  guard let text = value.require(Str) else { return false }
  pattern.matches(text)
}

pure parse_definition_value(value: Any) -> Result[Definition, Error] {
  guard let record = exact_object(value, ["name", "hostIds", "healthUrl", "unit", "expectedProducers", "lifecycle"]) else {
    return Err(refused(400, "invalid_request", "body must be an object with name, hostIds, healthUrl, and optional unit, expectedProducers, and lifecycle"))
  }
  guard "name" in record else {
    return Err(refused(400, "invalid_request", "name must be 1-32 lowercase letters, digits, or hyphens, starting with a letter"))
  }
  guard let name = record.get("name")?.require(Str) else {
    return Err(refused(400, "invalid_request", "name must be 1-32 lowercase letters, digits, or hyphens, starting with a letter"))
  }
  if !SERVICE_NAME.matches(name) {
    return Err(refused(400, "invalid_request", "name must be 1-32 lowercase letters, digits, or hyphens, starting with a letter"))
  }
  guard "hostIds" in record else { return Err(refused(400, "invalid_request", HOST_LIST_RULE)) }
  guard let host_ids = host_id_list(record.get("hostIds")?, MAX_LISTED_HOSTS) else {
    return Err(refused(400, "invalid_request", HOST_LIST_RULE))
  }
  var lifecycle = "continuous"
  if "lifecycle" in record {
    let raw_lifecycle = record.get("lifecycle") ?? null
    if raw_lifecycle != null {
      guard let item = raw_lifecycle.require(Str) else {
        return Err(refused(400, "invalid_request", "lifecycle must be continuous or finite"))
      }
      if item != "continuous" and item != "finite" {
        return Err(refused(400, "invalid_request", "lifecycle must be continuous or finite"))
      }
      lifecycle = item
    }
  }
  var url: Str? = null
  var url_present = false
  if "healthUrl" in record {
    url_present = true
    let raw = record.get("healthUrl")?
    if raw != null {
      guard let checked = health_url(raw) else {
        return Err(refused(400, "invalid_request", HEALTH_URL_RULE))
      }
      url = checked
    }
  }
  if url_present and url == null and lifecycle == "continuous" {
    return Err(refused(400, "invalid_request", HEALTH_URL_RULE))
  }
  if lifecycle == "continuous" and !url_present {
    return Err(refused(400, "invalid_request", HEALTH_URL_RULE))
  }
  var unit: Str? = null
  if "unit" in record {
    let raw = record.get("unit")?
    if raw != null {
      guard let text = raw.require(Str) else {
        return Err(refused(400, "invalid_request", "unit must be 1-128 letters, digits, or ._@- starting with a letter or digit"))
      }
      if !UNIT.matches(text) {
        return Err(refused(400, "invalid_request", "unit must be 1-128 letters, digits, or ._@- starting with a letter or digit"))
      }
      unit = text
    }
  }
  var expected: Int? = null
  if "expectedProducers" in record {
    let raw = record.get("expectedProducers")?
    if raw != null {
      guard let value_checked = expected_producers(raw) else {
        return Err(refused(400, "invalid_request", "expectedProducers must be an integer from 1 to 256, or null"))
      }
      expected = value_checked
    }
  }
  if lifecycle == "finite" and expected != null {
    return Err(refused(400, "invalid_request", FINITE_PRODUCERS_RULE))
  }
  Ok(Definition(name:, hostIds: host_ids, healthUrl: url, unit:, expectedProducers: expected, lifecycle:))
}

## Parse the create body from its JSON text.
export pure parse_definition(text: Str) -> Result[Definition, Error] {
  let parsed = json.decode(text)
  if parsed is Err(_) {
    return Err(refused(400, "invalid_request", "body must be an object with name, hostIds, healthUrl, and optional unit, expectedProducers, and lifecycle"))
  }
  parse_definition_value(parsed?)
}

## Parse an update body from its JSON text.
export pure parse_update(text: Str) -> Result[Update, Error] {
  let parsed = json.decode(text)
  if parsed is Err(_) {
    return Err(refused(400, "invalid_request", "body must be an object with at least one of hostIds, healthUrl, unit, expectedProducers, and lifecycle"))
  }
  guard let record = exact_object(parsed?, ["hostIds", "healthUrl", "unit", "expectedProducers", "lifecycle"]) else {
    return Err(refused(400, "invalid_request", "body must be an object with at least one of hostIds, healthUrl, unit, expectedProducers, and lifecycle"))
  }
  if record.keys().is_empty() {
    return Err(refused(400, "invalid_request", "body must be an object with at least one of hostIds, healthUrl, unit, expectedProducers, and lifecycle"))
  }
  var host_ids: List[Str]? = null
  if "hostIds" in record {
    guard let listed = host_id_list(record.get("hostIds")?, MAX_LISTED_HOSTS) else {
      return Err(refused(400, "invalid_request", HOST_LIST_RULE))
    }
    host_ids = listed
  }
  var has_health = false
  var url: Str? = null
  if "healthUrl" in record {
    has_health = true
    let raw = record.get("healthUrl")?
    if raw != null {
      guard let checked = health_url(raw) else {
        return Err(refused(400, "invalid_request", HEALTH_URL_RULE))
      }
      url = checked
    }
  }
  var has_unit = false
  var unit: Str? = null
  if "unit" in record {
    has_unit = true
    let raw = record.get("unit")?
    if raw != null {
      guard let text_unit = raw.require(Str) else {
        return Err(refused(400, "invalid_request", "unit must be 1-128 letters, digits, or ._@- starting with a letter or digit, or null"))
      }
      if !UNIT.matches(text_unit) {
        return Err(refused(400, "invalid_request", "unit must be 1-128 letters, digits, or ._@- starting with a letter or digit, or null"))
      }
      unit = text_unit
    }
  }
  var has_expected = false
  var expected: Int? = null
  if "expectedProducers" in record {
    has_expected = true
    let raw = record.get("expectedProducers")?
    if raw != null {
      guard let value_checked = expected_producers(raw) else {
        return Err(refused(400, "invalid_request", "expectedProducers must be an integer from 1 to 256, or null"))
      }
      expected = value_checked
    }
  }
  var has_lifecycle = false
  var lifecycle: Str? = null
  if "lifecycle" in record {
    has_lifecycle = true
    guard let item = record.get("lifecycle")?.require(Str) else {
      return Err(refused(400, "invalid_request", "lifecycle must be continuous or finite"))
    }
    if item != "continuous" and item != "finite" {
      return Err(refused(400, "invalid_request", "lifecycle must be continuous or finite"))
    }
    lifecycle = item
  }
  Ok(Update(hostIds: host_ids, has_health:, healthUrl: url, has_unit:, unit:, has_expected:, expectedProducers: expected, has_lifecycle:, lifecycle:))
}

## Parse a deployment marker body against the receiver clock.
export pure parse_marker(text: Str, now_ms: Int) -> Result[MarkerRequest, Error] {
  let parsed = json.decode(text)
  if parsed is Err(_) {
    return Err(refused(400, "invalid_request", "body must be an object with markerId, version, hostIds, an optional message, and an optional atMs"))
  }
  guard let record = exact_object(parsed?, ["markerId", "version", "message", "hostIds", "atMs"]) else {
    return Err(refused(400, "invalid_request", "body must be an object with markerId, version, hostIds, an optional message, and an optional atMs"))
  }
  guard "markerId" in record else {
    return Err(refused(400, "invalid_request", "markerId must be 1-128 letters, digits, or ._:- starting with a letter or digit"))
  }
  guard let marker_id = record.get("markerId")?.require(Str) else {
    return Err(refused(400, "invalid_request", "markerId must be 1-128 letters, digits, or ._:- starting with a letter or digit"))
  }
  if !MARKER_ID.matches(marker_id) {
    return Err(refused(400, "invalid_request", "markerId must be 1-128 letters, digits, or ._:- starting with a letter or digit"))
  }
  guard "version" in record else {
    return Err(refused(400, "invalid_request", "version must be 1-128 letters, digits, or ._:+- starting with a letter or digit"))
  }
  guard let version = record.get("version")?.require(Str) else {
    return Err(refused(400, "invalid_request", "version must be 1-128 letters, digits, or ._:+- starting with a letter or digit"))
  }
  if !MARKER_VERSION.matches(version) {
    return Err(refused(400, "invalid_request", "version must be 1-128 letters, digits, or ._:+- starting with a letter or digit"))
  }
  var message: Str? = null
  if "message" in record {
    let raw = record.get("message")?
    if raw != null {
      guard let text_message = raw.require(Str) else {
        return Err(refused(400, "invalid_request", "message must be at most 1000 characters"))
      }
      if host_admin.utf16_len(text_message) > MAX_MARKER_MESSAGE_LENGTH {
        return Err(refused(400, "invalid_request", "message must be at most 1000 characters"))
      }
      message = text_message
    }
  }
  guard "hostIds" in record else { return Err(refused(400, "invalid_request", "hostIds must be 1-64 distinct host ids")) }
  guard let host_ids = host_id_list(record.get("hostIds")?, MAX_SERVICE_HOSTS) else {
    return Err(refused(400, "invalid_request", "hostIds must be 1-64 distinct host ids"))
  }
  var at_ms: Int? = null
  if "atMs" in record {
    let raw = record.get("atMs")?
    var number: Int? = null
    if let Ok(integer) = raw.require(Int) {
      number = integer
    } else if let Ok(decimal) = raw.require(Float) {
      guard let whole = decimal.floor() else {
        return Err(refused(400, "invalid_request", "atMs must be epoch milliseconds as a safe integer"))
      }
      if whole.float() == decimal and whole >= -9007199254740991 and whole <= 9007199254740991 { number = whole }
    }
    guard let value_checked = number else {
      return Err(refused(400, "invalid_request", "atMs must be epoch milliseconds as a safe integer"))
    }
    if value_checked < now_ms - DEPLOYMENT_RETENTION_MS {
      return Err(refused(400, "invalid_request", "atMs is older than the 30-day marker retention"))
    }
    if value_checked > now_ms + MARKER_FUTURE_SKEW_MS {
      return Err(refused(400, "invalid_request", "atMs is more than 5 minutes in the future"))
    }
    at_ms = value_checked
  }
  Ok(MarkerRequest(markerId: marker_id, version:, message: annotation(message), hostIds: host_ids, atMs: at_ms))
}

## Replace control characters in a marker message with spaces.
export pure annotation(value: Str?) -> Str? {
  guard let text = value else { return null }
  var result = ""
  for i in range(text.count_chars()) {
    let ch = text[i..i + 1]
    let cp = ch.ord() ?? 0
    result += if cp <= 31 or cp == 127 { " " } else { ch }
  }
  result
}

## Extract a bare deployment token from an Authorization header.
export pure bearer_token(header: Str?) -> Str? {
  guard let text_header = header else { return null }
  let parts = BEARER.captures(text_header)
  if parts.is_empty() { return null }
  parts[1]
}

proc service_row(db: SqliteDb, name: Str) -> Result[ServiceRow?, Error] {
  let rows = sqlite.rows(db, "SELECT * FROM services WHERE name = ?", [name])?.require(List[ServiceRow])?
  return Ok(null) when rows.is_empty()
  Ok(rows[0])
}

proc host_refusal(db: SqliteDb, host_ids: List[Str], listed: List[Str]) -> Result[Str?, Error] {
  var current = 0
  for host_id in host_ids {
    let rows = sqlite.rows(db, "SELECT revoked_at_ms, retired_at_ms FROM hosts WHERE host_id = ?", [host_id])?.require(List[HostState])?
    if rows.is_empty() {
      return Ok(f"host {host_id} is unknown, revoked, or retired")
    }
    let host = rows[0]
    let bad = if host.retired_at_ms == null { host.revoked_at_ms != null } else { !(host_id in listed) }
    if bad {
      return Ok(f"host {host_id} is unknown, revoked, or retired")
    }
    if host.retired_at_ms == null { current += 1 }
  }
  if current > MAX_SERVICE_HOSTS { return Ok(HOST_LIST_RULE) }
  Ok(null)
}

pure service_fields(row: ServiceRow) -> Result[Str, Error] {
  let hosts_json = json.encode(json.decode(row.host_ids)?)?
  let expected = if let count = row.expected_producers { f",\"expectedProducers\":{count}" } else { "" }
  let lifecycle = if row.lifecycle == "finite" { ",\"lifecycle\":\"finite\"" } else { "" }
  Ok(f"\"name\":{json.encode(row.name)?},\"hostIds\":{hosts_json},\"healthUrl\":{json.encode(row.health_url)?},\"unit\":{json.encode(row.unit)?}{expected}{lifecycle},\"createdAtMs\":{row.created_at_ms}")
}

pure created_json(definition: Definition, now_ms: Int, deploy_token: Str, ingest_token: Str) -> Result[Str, Error] {
  let expected = if let count = definition.expectedProducers { f",\"expectedProducers\":{count}" } else { "" }
  let lifecycle = if definition.lifecycle == "finite" { ",\"lifecycle\":\"finite\"" } else { "" }
  Ok(f"{{\"name\":{json.encode(definition.name)?},\"hostIds\":{json.encode(definition.hostIds)?},\"healthUrl\":{json.encode(definition.healthUrl)?},\"unit\":{json.encode(definition.unit)?}{expected}{lifecycle},\"createdAtMs\":{now_ms},\"deployToken\":{json.encode(deploy_token)?},\"ingestToken\":{json.encode(ingest_token)?}}}")
}

## Create a service and return both one-time credentials.
export proc create_service(db: SqliteDb, request: transport.Request, now_ms: Int) -> Result[transport.Response, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  if request.body.len() > MAX_SERVICE_BODY_BYTES {
    return Ok(failure(413, "too_large", "body exceeds the cap"))
  }
  let text = request.body.decode_lossy()
  let parsed = match parse_definition(text) {
    Ok(value) => value
    Err(host_admin.AdminError.Refused {status, code, message}) => { return Ok(failure(status, code, message)) }
    Err(error) => { return Err(error) }
  }
  if parsed.name == RUNTIME_METRICS_SERVICE {
    return Ok(failure(400, "invalid_request", "this service name is reserved for runtime telemetry"))
  }
  let deploy_token = host_admin.generate_token()?
  let ingest_token = host_admin.generate_token()?
  if let existing = service_row(db, parsed.name)? {
    return Ok(failure(409, "conflict", "a service with this name exists"))
  }
  if let refusal = host_refusal(db, parsed.hostIds, [])? {
    return Ok(failure(400, "invalid_request", refusal))
  }
  let _ = db.execute("INSERT INTO services (name, token_hash, ingest_token_hash, host_ids, health_url, unit, expected_producers, lifecycle, created_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", [parsed.name, host_admin.token_hash(deploy_token), host_admin.token_hash(ingest_token), json.encode(parsed.hostIds)?, parsed.healthUrl, parsed.unit, parsed.expectedProducers, parsed.lifecycle, now_ms])?
  let body = created_json(parsed, now_ms, deploy_token, ingest_token)?
  db.commit()
  Ok(response(201, body))
}

## Update service fields; an unset field keeps its stored value.
export proc update_service(db: SqliteDb, name: Str, request: transport.Request) -> Result[transport.Response, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  if request.body.len() > MAX_SERVICE_BODY_BYTES {
    return Ok(failure(413, "too_large", "body exceeds the cap"))
  }
  let text = request.body.decode_lossy()
  let parsed = match parse_update(text) {
    Ok(value) => value
    Err(host_admin.AdminError.Refused {status, code, message}) => { return Ok(failure(status, code, message)) }
    Err(error) => { return Err(error) }
  }
  guard let row = service_row(db, name)? else {
    return Ok(failure(404, "not_found", "service not found"))
  }
  if let host_ids = parsed.hostIds {
    let listed = json.decode(row.host_ids)?.require(List[Str])?
    if let refusal = host_refusal(db, host_ids, listed)? {
      return Ok(failure(400, "invalid_request", refusal))
    }
  }
  let next_hosts = if let host_ids = parsed.hostIds { json.encode(host_ids)? } else { row.host_ids }
  let next_url = if parsed.has_health { parsed.healthUrl } else { row.health_url }
  let next_unit = if parsed.has_unit { parsed.unit } else { row.unit }
  let next_expected = if parsed.has_expected { parsed.expectedProducers } else { row.expected_producers }
  let next_lifecycle = if parsed.has_lifecycle { parsed.lifecycle ?? row.lifecycle } else { row.lifecycle }
  if next_lifecycle == "finite" and next_expected != null {
    return Ok(failure(400, "invalid_request", FINITE_PRODUCERS_RULE))
  }
  if next_lifecycle == "continuous" and next_url == null and (parsed.has_health or parsed.has_lifecycle) {
    return Ok(failure(400, "invalid_request", HEALTH_URL_RULE))
  }
  let _ = db.execute("UPDATE services SET host_ids = ?, health_url = ?, unit = ?, expected_producers = ?, lifecycle = ? WHERE name = ?", [next_hosts, next_url, next_unit, next_expected, next_lifecycle, name])?
  if next_url != row.health_url {
    let _ = db.execute("DELETE FROM service_probe_results WHERE service = ?", [name])?
    let _ = db.execute("DELETE FROM service_probe_transitions WHERE service = ?", [name])?
  }
  let updated = ServiceRow(name: row.name, token_hash: row.token_hash, ingest_token_hash: row.ingest_token_hash, host_ids: next_hosts, health_url: next_url, unit: next_unit, expected_producers: next_expected, lifecycle: next_lifecycle, created_at_ms: row.created_at_ms)
  let body = f"{{{service_fields(updated)?}}}"
  db.commit()
  Ok(response(200, body))
}

## Rotate only the deploy credential.
export proc rotate_deploy_token(db: SqliteDb, name: Str) -> Result[transport.Response, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  guard let _ = service_row(db, name)? else {
    return Ok(failure(404, "not_found", "service not found"))
  }
  let token = host_admin.generate_token()?
  let _ = db.execute("UPDATE services SET token_hash = ? WHERE name = ?", [host_admin.token_hash(token), name])?
  db.commit()
  Ok(response(200, f"{{\"name\":{json.encode(name)?},\"deployToken\":{json.encode(token)?}}}"))
}

## Rotate only the ingest credential.
export proc rotate_ingest_token(db: SqliteDb, name: Str) -> Result[transport.Response, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  guard let _ = service_row(db, name)? else {
    return Ok(failure(404, "not_found", "service not found"))
  }
  let token = host_admin.generate_token()?
  let _ = db.execute("UPDATE services SET ingest_token_hash = ? WHERE name = ?", [host_admin.token_hash(token), name])?
  db.commit()
  Ok(response(200, f"{{\"name\":{json.encode(name)?},\"ingestToken\":{json.encode(token)?}}}"))
}

## Delete a service with its markers and probe state.
export proc delete_service(db: SqliteDb, name: Str) -> Result[transport.Response, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  guard let _ = service_row(db, name)? else {
    return Ok(failure(404, "not_found", "service not found"))
  }
  let _ = db.execute("DELETE FROM service_deployments WHERE service = ?", [name])?
  let _ = db.execute("DELETE FROM service_probe_results WHERE service = ?", [name])?
  let _ = db.execute("DELETE FROM service_probe_transitions WHERE service = ?", [name])?
  let _ = db.execute("DELETE FROM services WHERE name = ?", [name])?
  db.commit()
  Ok(transport.Response(status: 204, media: "", body: b"", retry_after_seconds: null))
}

## Whether a token matches the service's deploy credential.
export proc authenticate_deploy_token(db: SqliteDb, name: Str, token: Str?) -> Result[Bool, Error] {
  guard let supplied = token else { return Ok(false) }
  guard let row = service_row(db, name)? else { return Ok(false) }
  let digest = host_admin.token_hash(supplied)
  Ok(crypto.constant_time_equal(bytes.from_text(row.token_hash), bytes.from_text(digest)))
}

## Whether a token matches the service's ingest credential.
export proc authenticate_ingest_token(db: SqliteDb, name: Str, token: Str?) -> Result[Bool, Error] {
  guard let supplied = token else { return Ok(false) }
  guard let row = service_row(db, name)? else { return Ok(false) }
  guard let stored = row.ingest_token_hash else { return Ok(false) }
  let digest = host_admin.token_hash(supplied)
  Ok(crypto.constant_time_equal(bytes.from_text(stored), bytes.from_text(digest)))
}

pure hex_byte(hex: Str, offset: Int) -> Int {
  let digits = "0123456789abcdef"
  let hi = digits.find(hex[offset..offset + 1]) ?? 0
  let lo = digits.find(hex[offset + 1..offset + 2]) ?? 0
  hi * 16 + lo
}

pure hex_pair(value: Int) -> Str {
  let digits = "0123456789abcdef"
  digits[value / 16..value / 16 + 1] + digits[value % 16..value % 16 + 1]
}

## Deterministic deployment id derived from service and marker id.
export pure marker_deployment_id(service: Str, marker_id: Str) -> Str {
  let digest = hash.sha256(bytes.from_text(f"service-marker\n{service}\n{marker_id}")).hex()
  let sixth = (hex_byte(digest, 12) % 16) + 128
  let eighth = (hex_byte(digest, 16) % 64) + 128
  let changed = digest[0..12] + hex_pair(sixth) + digest[14..16] + hex_pair(eighth) + digest[18..32]
  f"{changed[0..8]}-{changed[8..12]}-{changed[12..16]}-{changed[16..20]}-{changed[20..32]}"
}

pure same_marker(stored_hosts: List[Str], stored_payload: Any, request: MarkerRequest) -> Bool {
  guard let deployment = stored_payload.require(Map[Any]) else { return false }
  guard let versions_value = deployment.get("versions") else { return false }
  guard let versions = versions_value.require(List[Any]) else { return false }
  if versions.is_empty() { return false }
  guard let version_record = versions[0].require(Map[Any]) else { return false }
  guard let version_id_value = version_record.get("id") else { return false }
  guard let version = version_id_value.require(Str) else { return false }
  if !("message" in deployment) { return false }
  let message_value = deployment.get("message") ?? null
  var stored_message: Str? = null
  if message_value != null {
    guard let parsed_message = message_value.require(Str) else { return false }
    stored_message = parsed_message
  }
  var stored_at: Int? = null
  if request.atMs != null {
    guard let stored_at_value = deployment.get("atMs") else { return false }
    guard let parsed_at = stored_at_value.require(Int) else { return false }
    stored_at = parsed_at
  }
  let stored_joined = stored_hosts.join(",")
  let request_joined = request.hostIds.join(",")
  version == request.version and stored_message == request.message and stored_joined == request_joined and (request.atMs == null or stored_at == request.atMs)
}

## Record a deployment marker, or return the stored one for an identical repeat.
export proc mark_deployment(db: SqliteDb, name: Str, request: transport.Request, now_ms: Int) -> Result[transport.Response, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  let token = bearer_token(request.authorization)
  if !authenticate_deploy_token(db, name, token)? {
    return Ok(failure(401, "unauthorized", "deploy credential rejected"))
  }
  if request.body.len() > MAX_MARKER_BODY_BYTES {
    return Ok(failure(413, "too_large", "body exceeds the cap"))
  }
  let text = request.body.decode_lossy()
  let parsed = match parse_marker(text, now_ms) {
    Ok(value) => value
    Err(host_admin.AdminError.Refused {status, code, message}) => { return Ok(failure(status, code, message)) }
    Err(error) => { return Err(error) }
  }
  guard let service = service_row(db, name)? else {
    return Ok(failure(401, "unauthorized", "deploy credential rejected"))
  }
  let service_hosts = json.decode(service.host_ids)?.require(List[Str])?
  for host_id in parsed.hostIds {
    if !(host_id in service_hosts) {
      return Ok(failure(400, "invalid_request", f"host {host_id} is not a host of this service"))
    }
  }
  if let refusal = host_refusal(db, parsed.hostIds, [])? {
    return Ok(failure(400, "invalid_request", refusal))
  }
  let existing = sqlite.rows(db, "SELECT marker_id, host_ids, payload FROM service_deployments WHERE service = ? AND marker_id = ?", [name, parsed.markerId])?.require(List[MarkerRow])?
  if !existing.is_empty() {
    let row = existing[0]
    let stored_hosts = json.decode(row.host_ids)?.require(List[Str])?
    let stored_payload = json.decode(row.payload)?
    if same_marker(stored_hosts, stored_payload, parsed) {
      db.commit()
      return Ok(response(200, f"{{\"service\":{json.encode(name)?},\"markerId\":{json.encode(row.marker_id)?},\"hostIds\":{row.host_ids},\"deployment\":{row.payload}}}"))
    }
    return Ok(failure(409, "conflict", "this markerId was recorded with different content"))
  }
  let id = marker_deployment_id(name, parsed.markerId)
  let deployment_at = parsed.atMs ?? now_ms
  let message_json = json.encode(parsed.message)?
  let deployment = f"{{\"id\":{json.encode(id)?},\"atMs\":{deployment_at},\"source\":\"marker\",\"message\":{message_json},\"versions\":[{{\"id\":{json.encode(parsed.version)?},\"percentage\":100}}],\"deferred\":false}}"
  let hosts_json = json.encode(parsed.hostIds)?
  let _ = db.execute("INSERT INTO service_deployments (service, marker_id, id, at_ms, host_ids, payload) VALUES (?, ?, ?, ?, ?, ?)", [name, parsed.markerId, id, now_ms, hosts_json, deployment])?
  db.commit()
  Ok(response(201, f"{{\"service\":{json.encode(name)?},\"markerId\":{json.encode(parsed.markerId)?},\"hostIds\":{hosts_json},\"deployment\":{deployment}}}"))
}
