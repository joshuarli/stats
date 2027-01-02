##! Host registration, rotation, retirement, revocation, purge, and retired reads.
use collection
use host_list
use maintenance
use query
use transport

## Admin refusals carry the HTTP status and body code Node returns.
export error AdminError = Refused(status: Int, code: Str, message: Str)

const RETIRED_CONFLICT = "the host is retired; register a new host instead"
const RETIREMENT_RULE = "body must be an object with reason, 1-200 printable characters"
const RETIRED_PAGE_RULE = "retired hosts take name, limit from 1 to 500, and before, the next value of the previous page"
const MAX_REASON_LENGTH = 200
const MAX_RETIREMENT_BODY_BYTES = 4096
const PAGE_DEFAULT = 100
const PAGE_MAX = 500
const CURSOR = rx"\A([0-9]{1,15})_(h_[0-9a-f]{32})\z"
const LIMIT_PATTERN = rx"\A[0-9]{1,3}\z"
const HOST_ID = rx"\Ah_[0-9a-f]{32}\z"

## Decoded collection profile with canonical settings.
export type Collection = {profile: Str, sampleIntervalMs: Int, uploadIntervalMs: Int, requestTimeoutMs: Int, maxQueueSamples: Int, families: List[Str]}

type HostRow = {host_id: Str, token_hash: Str, revoked_at_ms: Int?, retired_at_ms: Int?, guest_of: Str?, collection: Str?}
type NamedHosts = {name: Str, host_ids: Str}
type Column = {name: Str}
type Count = {n: Int}
type Present = {present: Int}

pure refused(status: Int, code: Str, message: Str) -> Error {
  AdminError.Refused(status:, code:, message:)
}

# Node string length counts UTF-16 code units.
## Count UTF-16 code units the way JavaScript string length does.
export pure utf16_len(text: Str) -> Int {
  var total = 0
  for i in range(text.count_chars()) {
    let cp = text[i..i + 1].ord() ?? 0
    total += if cp > 65535 { 2 } else { 1 }
  }
  total
}

## Printability rule shared by host names and retirement reasons.
export pure printable(text: Str, maximum: Int) -> Bool {
  let length = utf16_len(text)
  return false when length < 1 or length > maximum
  for i in range(text.count_chars()) {
    let cp = text[i..i + 1].ord() ?? 0
    return false when cp < 32 or cp == 127
  }
  true
}

pure setting(value: Any, minimum: Int, maximum: Int) -> Int? {
  if let Ok(integer) = value.require(Int) {
    return integer when integer >= minimum and integer <= maximum
    return null
  }
  if let Ok(decimal) = value.require(Float) {
    if decimal < minimum.float() or decimal > maximum.float() { return null }
    guard let whole = decimal.floor() else { return null }
    if whole.float() != decimal { return null }
    return whole when whole >= minimum and whole <= maximum
  }
  null
}

const FAMILIES = ["cpu", "load", "mem", "uptime", "disks", "nets", "psi", "filesystems", "block", "gpu", "power", "services"]
const BASE_FAMILIES = ["cpu", "load", "mem", "uptime"]

pure resolve_families(value: Any) -> List[Str]? {
  guard let raw = value.require(List[Any]) else { return null }
  var chosen: List[Str] = []
  for item in raw {
    guard let name = item.require(Str) else { return null }
    if !(name in FAMILIES) or name in chosen { return null }
    chosen += [name]
  }
  var base = false
  for name in BASE_FAMILIES { if name in chosen { base = true } }
  if !base { return null }
  [name for name in FAMILIES if name in chosen]
}

## Validate and resolve collection settings exactly as Node's parseCollection.
export pure parse_collection(value: Any) -> Result[Collection?, Error] {
  guard let row = value.require(Map[Any]) else {
    return Err(refused(400, "invalid_request", "collection must be an object with a profile and optional overrides"))
  }
  for key in row.keys() {
    if !(key in ["profile", "sampleIntervalMs", "uploadIntervalMs", "requestTimeoutMs", "maxQueueSamples", "families"]) {
      let shown = if utf16_len(key) > 64 { key[0..64] } else { key }
      return Err(refused(400, "invalid_request", f"collection does not take {json.encode(shown)?}"))
    }
  }
  guard let profile_value = row.get("profile") else {
    return Err(refused(400, "invalid_request", "collection.profile must be one of persistent, economical, ephemeral"))
  }
  guard let profile = profile_value.require(Str) else {
    return Err(refused(400, "invalid_request", "collection.profile must be one of persistent, economical, ephemeral"))
  }
  var sample = 15000
  var upload = 30000
  var timeout = 10000
  var queue = 16
  if profile == "economical" {
    sample = 60000
    upload = 300000
    timeout = 10000
    queue = 120
  } else if profile == "ephemeral" {
    sample = 15000
    upload = 20000
    timeout = 5000
    queue = 64
  } else if profile != "persistent" {
    return Err(refused(400, "invalid_request", "collection.profile must be one of persistent, economical, ephemeral"))
  }
  if "sampleIntervalMs" in row {
    guard let value = setting(row.get("sampleIntervalMs")?, 15000, 3600000) else {
      return Err(refused(400, "invalid_request", "collection.sampleIntervalMs must be an integer from 15000 to 3600000"))
    }
    sample = value
  }
  if "uploadIntervalMs" in row {
    guard let value = setting(row.get("uploadIntervalMs")?, 10000, 3600000) else {
      return Err(refused(400, "invalid_request", "collection.uploadIntervalMs must be an integer from 10000 to 3600000"))
    }
    upload = value
  }
  if "requestTimeoutMs" in row {
    guard let value = setting(row.get("requestTimeoutMs")?, 100, 30000) else {
      return Err(refused(400, "invalid_request", "collection.requestTimeoutMs must be an integer from 100 to 30000"))
    }
    timeout = value
  }
  if "maxQueueSamples" in row {
    guard let value = setting(row.get("maxQueueSamples")?, 1, 256) else {
      return Err(refused(400, "invalid_request", "collection.maxQueueSamples must be an integer from 1 to 256"))
    }
    queue = value
  }
  if upload < sample + 5000 {
    return Err(refused(400, "invalid_request", "collection.uploadIntervalMs must be at least 5000 ms more than sampleIntervalMs, so that every upload has a sample to send"))
  }
  if queue * sample < upload {
    return Err(refused(400, "invalid_request", "collection.maxQueueSamples must hold the samples of one upload interval"))
  }
  var families = FAMILIES
  if "families" in row {
    guard let resolved = resolve_families(row.get("families")?) else {
      return Err(refused(400, "invalid_request", "collection.families must be distinct names from cpu, load, mem, uptime, disks, nets, psi, filesystems, block, gpu, power, services, with at least one of cpu, load, mem, uptime"))
    }
    families = resolved
  }
  Ok(Collection(profile:, sampleIntervalMs: sample, uploadIntervalMs: upload, requestTimeoutMs: timeout, maxQueueSamples: queue, families:))
}

## Canonical stored JSON in Node's property order.
export pure collection_json(value: Collection) -> Result[Str, Error] {
  Ok(f"{{\"profile\":{json.encode(value.profile)?},\"sampleIntervalMs\":{value.sampleIntervalMs},\"uploadIntervalMs\":{value.uploadIntervalMs},\"requestTimeoutMs\":{value.requestTimeoutMs},\"maxQueueSamples\":{value.maxQueueSamples},\"families\":{json.encode(value.families)?}}}")
}

## Generate one host bearer token in Node's format.
export proc generate_token() -> Result[Str, Error] {
  let raw = random.secure_bytes(32)?
  let encoded = raw.base64().replace("+", with: "-").replace("/", with: "_").delete("=")
  Ok("nft_" + encoded)
}

## SHA-256 hex digest of a token, as stored.
export pure token_hash(token: Str) -> Str {
  hash.sha256(bytes.from_text(token)).hex()
}

## Generate one host id in Node's format.
export proc generate_host_id() -> Result[Str, Error] {
  Ok("h_" + random.secure_bytes(16)?.hex())
}

pure response(status: Int, body: Str) -> transport.Response {
  transport.Response(status:, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null)
}

pure refusal(status: Int, code: Str, message: Str) -> transport.Response {
  response(status, f"{{\"error\":{{\"code\":{json.encode(code)?},\"message\":{json.encode(message)?}}}}}")
}

proc host_row(db: SqliteDb, host_id: Str) -> Result[HostRow?, Error] {
  let rows = sqlite.rows(db, "SELECT * FROM hosts WHERE host_id = ?", [host_id])?.require(List[HostRow])?
  return Ok(null) when rows.is_empty()
  Ok(rows[0])
}

proc full_host(db: SqliteDb, host_id: Str) -> Result[host_list.Host?, Error] {
  let rows = sqlite.rows(db, "SELECT * FROM hosts WHERE host_id = ?", [host_id])?.require(List[host_list.Host])?
  return Ok(null) when rows.is_empty()
  Ok(rows[0])
}

proc touch_history(db: SqliteDb, host_id: Str) -> Result[Unit, Error] {
  let _ = db.execute("INSERT INTO host_history_versions (host_id, version) VALUES (?, 1) ON CONFLICT(host_id) DO UPDATE SET version = version + 1", [host_id])?
}

## List every live host with the retired count when any host is retired.
export proc admin_list(db: SqliteDb, now_ms: Int) -> Result[transport.Response, Error] {
  fail "unsafe host list clock" when now_ms < -9007199254740991 or now_ms > 9007199254740991
  db.begin()
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, false)?
  let count = sqlite.rows(db, "SELECT count(*) AS n FROM hosts WHERE retired_at_ms IS NOT NULL")?.require(List[Count])?[0].n
  var last: Str? = null
  let items: List[Str] = collect {
    while true {
      let hosts = sqlite.rows(db, "SELECT * FROM hosts WHERE retired_at_ms IS NULL AND (? IS NULL OR host_id > ?) ORDER BY host_id LIMIT 128", [last, last])?.require(List[host_list.Host])?
      for host in hosts { yield host_list.summary(db, host, now_ms)? }
      break when hosts.len() < 128
      last = hosts[-1].host_id
    }
  }
  let retired = if count == 0 { "" } else { f",\"retiredHosts\":{count}" }
  let body = f"{{\"hosts\":[{items.join(",")}]{retired}}}"
  Ok(response(200, body))
}

## Read one host by id, including retired hosts.
export proc single(db: SqliteDb, host_id: Str, now_ms: Int) -> Result[transport.Response, Error] {
  db.begin()
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, false)?
  guard let host = full_host(db, host_id)? else {
    return Ok(refusal(404, "not_found", "host not found"))
  }
  Ok(response(200, host_list.summary(db, host, now_ms)?))
}

## Register a new host and return its one-time token.
export proc create_host(db: SqliteDb, request: transport.Request, now_ms: Int) -> Result[transport.Response, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  guard let text = request.body.utf8() else { return Ok(refusal(400, "invalid_request", "body must be valid JSON")) }
  guard let parsed = json.decode(text) else { return Ok(refusal(400, "invalid_request", "body must be valid JSON")) }
  guard let body = parsed.require(Map[Any]) else {
    return Ok(refusal(400, "invalid_request", "name is required"))
  }
  guard let raw_name_value = body.get("name") else {
    return Ok(refusal(400, "invalid_request", "name is required"))
  }
  guard let raw_name = raw_name_value.require(Str) else {
    return Ok(refusal(400, "invalid_request", "name is required"))
  }
  let name = raw_name.trim()
  if !printable(name, 64) {
    return Ok(refusal(400, "invalid_request", "host name must be 1-64 printable characters"))
  }
  var collection: Collection? = null
  if "collection" in body {
    match parse_collection(body.get("collection")?) {
      Ok(value) => { collection = value }
      Err(AdminError.Refused {status, code, message}) => { return Ok(refusal(status, code, message)) }
      Err(error) => { return Err(error) }
    }
  }
  let host_id = generate_host_id()?
  let token = generate_token()?
  let stored = if let value = collection { collection_json(value)? } else { null }
  let _ = db.execute("INSERT INTO hosts (host_id, name, token_hash, created_at_ms, collection) VALUES (?, ?, ?, ?, ?)", [host_id, name, token_hash(token), now_ms, stored])?
  db.commit()
  var extra = ""
  if let value = collection {
    extra = ",\"collection\":" + collection_json(value)?
  }
  Ok(response(201, f"{{\"hostId\":{json.encode(host_id)?},\"name\":{json.encode(name)?}{extra},\"token\":{json.encode(token)?}}}"))
}

## Replace collection settings or the guest parent of one host.
export proc patch_host(db: SqliteDb, host_id: Str, request: transport.Request, now_ms: Int) -> Result[transport.Response, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  guard let text = request.body.utf8() else { return Ok(refusal(400, "invalid_request", "body must be valid JSON")) }
  guard let parsed = json.decode(text) else { return Ok(refusal(400, "invalid_request", "body must be valid JSON")) }
  guard let fields = parsed.require(Map[Any]) else {
    return Ok(refusal(400, "invalid_request", "body must be an object with collection, an object or null, or guestOf, a host id or null"))
  }
  if fields.keys().len() != 1 or !("collection" in fields or "guestOf" in fields) {
    return Ok(refusal(400, "invalid_request", "body must be an object with collection, an object or null, or guestOf, a host id or null"))
  }
  if "collection" in fields {
    let value = fields.get("collection")?
    var stored_value: Collection? = null
    if value != null {
      match parse_collection(value) {
        Ok(parsed_collection) => { stored_value = parsed_collection }
        Err(AdminError.Refused {status, code, message}) => { return Ok(refusal(status, code, message)) }
        Err(error) => { return Err(error) }
      }
    }
    guard let host = host_row(db, host_id)? else {
      return Ok(refusal(404, "not_found", "host not found"))
    }
    if host.retired_at_ms != null {
      return Ok(refusal(409, "conflict", RETIRED_CONFLICT))
    }
    let stored = if let item = stored_value { collection_json(item)? } else { null }
    let _ = db.execute("UPDATE hosts SET collection = ? WHERE host_id = ?", [stored, host_id])?
    touch_history(db, host_id)?
    db.commit()
    let rendered = if let item = stored_value { collection_json(item)? } else { "null" }
    return Ok(response(200, f"{{\"hostId\":{json.encode(host_id)?},\"collection\":{rendered}}}"))
  }
  let requested = fields.get("guestOf")?
  var guest_of: Str? = null
  if requested != null {
    guard let text_value = requested.require(Str) else {
      return Ok(refusal(400, "invalid_request", "body must be an object with collection, an object or null, or guestOf, a host id or null"))
    }
    guest_of = text_value
  }
  guard let host = host_row(db, host_id)? else {
    return Ok(refusal(404, "not_found", "host not found"))
  }
  if host.retired_at_ms != null {
    return Ok(refusal(409, "conflict", RETIRED_CONFLICT))
  }
  if let parent_id = guest_of {
    let parent = host_row(db, parent_id)?
    var denied_message: Str? = null
    if let item = parent {
      if item.retired_at_ms != null {
        denied_message = "guestOf must name a registered host that is not retired"
      } else if parent_id == host_id {
        denied_message = "a host cannot be its own guest"
      } else if item.guest_of != null {
        denied_message = "guestOf names a host that is a guest itself"
      } else {
        let guests = sqlite.rows(db, "SELECT 1 AS present FROM hosts WHERE guest_of = ? AND retired_at_ms IS NULL LIMIT 1", [host_id])?.require(List[Present])?
        if !guests.is_empty() { denied_message = "this host has guests of its own" }
      }
    } else {
      denied_message = "guestOf must name a registered host that is not retired"
    }
    if let message = denied_message {
      return Ok(refusal(400, "invalid_request", message))
    }
  }
  let _ = db.execute("UPDATE hosts SET guest_of = ? WHERE host_id = ?", [guest_of, host_id])?
  db.commit()
  Ok(response(200, f"{{\"hostId\":{json.encode(host_id)?},\"guestOf\":{json.encode(guest_of)?}}}"))
}

## Rotate the bearer token of a host that is not retired.
export proc rotate_host(db: SqliteDb, host_id: Str) -> Result[transport.Response, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  guard let _ = host_row(db, host_id)? else {
    return Ok(refusal(404, "not_found", "host not found"))
  }
  let token = generate_token()?
  let changed = db.execute("UPDATE hosts SET token_hash = ?, revoked_at_ms = NULL WHERE host_id = ? AND retired_at_ms IS NULL", [token_hash(token), host_id])?
  if changed == 0 {
    return Ok(refusal(409, "conflict", RETIRED_CONFLICT))
  }
  db.commit()
  Ok(response(200, f"{{\"hostId\":{json.encode(host_id)?},\"token\":{json.encode(token)?}}}"))
}

## Parse and trim the retirement reason from a bounded body.
export pure retirement_reason(text: Str?) -> Str? {
  guard let body_text = text else { return null }
  guard let parsed = json.decode(body_text) else { return null }
  guard let row = parsed.require(Map[Any]) else { return null }
  if row.keys().len() != 1 or !("reason" in row) { return null }
  guard let raw_value = row.get("reason") else { return null }
  guard let raw = raw_value.require(Str) else { return null }
  let reason = raw.trim()
  if !printable(reason, MAX_REASON_LENGTH) { return null }
  reason
}

## Retire a host; a repeated retirement keeps the first answer.
export proc retire_host(db: SqliteDb, host_id: Str, request: transport.Request, now_ms: Int) -> Result[transport.Response, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  let text = if request.body.len() > MAX_RETIREMENT_BODY_BYTES { null } else {
    match request.body.utf8() {
      Ok(value) => value
      Err(_) => { return Ok(refusal(400, "invalid_request", RETIREMENT_RULE)) }
    }
  }
  guard let reason = retirement_reason(text) else {
    return Ok(refusal(400, "invalid_request", RETIREMENT_RULE))
  }
  let _ = db.execute("UPDATE hosts SET retired_at_ms = ?, retired_reason = ?, revoked_at_ms = COALESCE(revoked_at_ms, ?) WHERE host_id = ? AND retired_at_ms IS NULL", [now_ms, reason, now_ms, host_id])?
  guard let host = full_host(db, host_id)? else {
    return Ok(refusal(404, "not_found", "host not found"))
  }
  let body = host_list.summary(db, host, now_ms)?
  db.commit()
  Ok(response(200, body))
}

## Revoke a host credential without deleting history.
export proc revoke_host(db: SqliteDb, host_id: Str, now_ms: Int) -> Result[transport.Response, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  guard let _ = host_row(db, host_id)? else {
    return Ok(refusal(404, "not_found", "host not found"))
  }
  let _ = db.execute("UPDATE hosts SET revoked_at_ms = ? WHERE host_id = ?", [now_ms, host_id])?
  db.commit()
  Ok(transport.Response(status: 204, media: "", body: b"", retry_after_seconds: null))
}

## Delete a host and its measurements unless a service still lists it.
export proc purge_host(db: SqliteDb, host_id: Str) -> Result[transport.Response, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  guard let _ = host_row(db, host_id)? else {
    return Ok(refusal(404, "not_found", "host not found"))
  }
  let services = sqlite.rows(db, "SELECT name, host_ids FROM services ORDER BY name")?.require(List[NamedHosts])?
  for service in services {
    let hosts = json.decode(service.host_ids)?.require(List[Str])?
    if host_id in hosts {
      return Ok(refusal(409, "conflict", f"service {service.name} lists this host"))
    }
  }
  let _ = db.execute("DELETE FROM samples WHERE host_id = ?", [host_id])?
  let _ = db.execute("DELETE FROM rollups WHERE host_id = ?", [host_id])?
  let _ = db.execute("DELETE FROM rollup_pending_hours WHERE host_id = ?", [host_id])?
  let _ = db.execute("DELETE FROM host_system WHERE host_id = ?", [host_id])?
  let _ = db.execute("DELETE FROM host_history_versions WHERE host_id = ?", [host_id])?
  let _ = db.execute("UPDATE hosts SET guest_of = NULL WHERE guest_of = ?", [host_id])?
  let _ = db.execute("DELETE FROM hosts WHERE host_id = ?", [host_id])?
  db.commit()
  Ok(transport.Response(status: 204, media: "", body: b"", retry_after_seconds: null))
}

type RetiredQuery = {name: Str?, limit: Int, before_at: Int?, before_host: Str?}

pure parse_retired(target: Str) -> Result[RetiredQuery?, Error] {
  let items = query.params(target)
  for key in query.keys(items) {
    if !(key in ["name", "limit", "before"]) { return Ok(null) }
  }
  let name = query.first(items, "name")
  if let value = name {
    if !printable(value, 64) { return Ok(null) }
  }
  let limit_text = query.first(items, "limit") ?? f"{PAGE_DEFAULT}"
  if !LIMIT_PATTERN.matches(limit_text) { return Ok(null) }
  let limit = limit_text as Int
  if limit < 1 or limit > PAGE_MAX { return Ok(null) }
  let before_text = query.first(items, "before")
  var before_at: Int? = null
  var before_host: Str? = null
  if let value = before_text {
    let parts = CURSOR.captures(value)
    if parts.is_empty() { return Ok(null) }
    before_at = parts[1] as Int
    before_host = parts[2]
  }
  Ok(RetiredQuery(name:, limit:, before_at:, before_host:))
}

## One page of retired hosts, newest retirement first.
export proc retired(db: SqliteDb, target: Str, now_ms: Int) -> Result[transport.Response, Error] {
  fail "unsafe host list clock" when now_ms < -9007199254740991 or now_ms > 9007199254740991
  let selection = match parse_retired(target) {
    Ok(value) => value
    Err(error) => { return Err(error) }
  }
  guard let chosen = selection else {
    return Ok(refusal(400, "invalid_request", RETIRED_PAGE_RULE))
  }
  db.begin()
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, false)?
  var filters = "retired_at_ms IS NOT NULL"
  var values: List[Union[Int, Float, Str, Bytes, Bool]?] = []
  if let at = chosen.before_at {
    filters += " AND (retired_at_ms, host_id) < (?, ?)"
    values += [at, chosen.before_host]
  }
  if let name = chosen.name {
    filters += " AND name = ?"
    values += [name]
  }
  values += [chosen.limit + 1]
  let found = sqlite.rows(db, f"SELECT * FROM hosts WHERE {filters} ORDER BY retired_at_ms DESC, host_id DESC LIMIT ?", values)?.require(List[host_list.Host])?
  let count = if found.len() > chosen.limit { chosen.limit } else { found.len() }
  let page = found[0..count]
  let items: List[Str] = collect {
    for host in page { yield host_list.summary(db, host, now_ms)? }
  }
  var next = "null"
  if found.len() > chosen.limit and !page.is_empty() {
    let last = page[-1]
    next = json.encode(f"{last.retired_at_ms ?? 0}_{last.host_id}")?
  }
  db.commit()
  Ok(response(200, f"{{\"hosts\":[{items.join(",")}],\"next\":{next}}}"))
}
