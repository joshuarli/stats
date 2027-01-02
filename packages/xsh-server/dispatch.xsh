##! Route dispatch for the Stats server.
##!
##! Today's authoritative reads and ingest come from packages/xsh-receiver; the
##! receiver and observation route lanes join here.
use assets
use config
use frame_error
use history
use history_frame
use history_window
use host_details
use host_list
use http
use maintenance
use metrics
use runtime
use service_detail
use service_list
use storage
use system_record
use transport
use wire

const IDENTITY = rx"\A(user:[^\s,]+|tags:tag:[a-z0-9-]+(,tag:[a-z0-9-]+)*)\z"
const HOST_TOKEN = rx"\ABearer (nft_[A-Za-z0-9_-]{43})\z"
const HOST_PATH = rx"\A/api/v1/hosts/(h_[0-9a-f]{32})/(latest|system)\z"
const PAGE_HOST = rx"\A/host/[A-Za-z0-9:_-]+\z"
const PAGE_SERVICE = rx"\A/service/[A-Za-z0-9:_-]+\z"
const SUMMARY_PATH = rx"\A/api/v1/hosts/(h_[0-9a-f]{32})/history\z"
const SERVICE_MARKER = rx"\A/ingest/services/([^/]+)/deployments\z"
const OBSERVE_BATCH = rx"\A/ingest/observe/v1/([a-z][a-z0-9-]{0,31})/batches\z"
const API_SUFFIX = rx"\A/(hosts|admin/hosts|services|admin/services)(/[A-Za-z0-9:_-]+)*\z"
const API_MARKER_SUFFIX = rx"\A/services/[^/]+/deployments\z"
const HOST_RETIRE_SUFFIX = rx"\A/admin/hosts/[^/]+/retire\z"
const OBSERVE_PREFIX = "/api/observe"
const ASSET_CACHE = "private, max-age=31536000, immutable"
const INGEST_MEDIA = "application/vnd.stats.ingest.v2"
const HISTORY_MEDIA = "application/vnd.stats.history.v1"
const MAX_MARKER_BODY = 8192
const MAX_OBSERVE_BODY = 1024

## Request-scoped server state needed by route dispatch.
export type Context = {
  database: Path, metrics_database: Path, assets_dir: Path, state_path: Path,
  auth: config.Auth, loopback: Bool, transport: Str, now_ms: Int,
  release: Str?, source_commit: Str?, start_time_ms: Int, installation_version: Int,
}
type Decision = {ok: Bool, status: Int, message: Str}
type StateRow = {state: Str}
type Param = {key: Str, value: Str}
type CompletedRow = {completed_at_ms: Int}
type CountVersion = {version: Int}
type Exists = {present: Int}
type ServiceToken = {token_hash: Str}
type ServiceIngest = {ingest_token_hash: Str?}
type Chosen = {window: history_window.Window, families: history.Selection}
enum HistorySelection { Read(history_window.Window, history.Selection), Reject(Str) }
enum Query { InvalidWindow, Host(Str, HistorySelection) }

## Build an error response with the standard JSON error envelope.
export proc problem(status: Int, code: Str, message: Str, retry_after: Int? = null) -> Result[http.Response, Error] {
  let body = json.encode({error: {code, message}})?
  var headers: List[http.Header] = []
  if let delay = retry_after { headers += [http.Header(name: "Retry-After", value: f"{delay}")] }
  Ok(http.Response(status: status, media: "application/json", body: bytes.from_text(body), headers: headers))
}

proc log_line(event: Str, fields: Str) {
  let event_json = json.encode(event) ?? "\"\""
  eprint --flush f"""{{"event":{event_json}{fields}}}"""
}

proc log_ingest(code: Str) {
  log_line("ingest_rejected", f""","code":{json.encode(code) ?? "\"\""}""")
}

proc log_ingest_host(host_id: Str, code: Str) {
  log_line("ingest_rejected", f""","hostId":{json.encode(host_id) ?? "\"\""},"code":{json.encode(code) ?? "\"\""}""")
}

proc log_marker(code: Str) {
  log_line("deploy_mark_rejected", f""","code":{json.encode(code) ?? "\"\""}""")
}

proc log_failed(method: Str, path: Str, message: Str) {
  let safe_path = if path.byte_len() > 256 { path[..256] } else { path }
  let safe_message = if message.byte_len() > 200 { message[..200] } else { message }
  log_line("request_failed", f""","method":{json.encode(method) ?? "\"\""},"path":{json.encode(safe_path) ?? "\"\""},"message":{json.encode(safe_message) ?? "\"\""}""")
}

pure has_header(headers: List[http.Header], name: Str) -> Bool {
  headers |> any { .name.lower() == name.lower() }
}

pure with_header(headers: List[http.Header], name: Str, value: Str) -> List[http.Header] {
  if has_header(headers, name) {
    [if item.name.lower() == name.lower() { http.Header(name: item.name, value: value) } else { item } for item in headers]
  } else {
    [@headers, http.Header(name: name, value: value)]
  }
}

pure is_json(request: http.Request) -> Bool {
  (http.header(request, "content-type") ?? "").split(";")[0].trim().lower() == "application/json"
}

proc bearer(request: http.Request) -> Str? {
  guard let raw = http.header(request, "authorization") else { return null }
  let parts = HOST_TOKEN.captures(raw)
  if parts.len() == 2 { parts[1] } else { null }
}

pure cross_site(request: http.Request) -> Bool {
  if request.method == "GET" or request.method == "HEAD" or request.method == "OPTIONS" { return false }
  if let origin = http.header(request, "origin") {
    if origin != request.origin { return true }
  }
  http.header(request, "sec-fetch-site") == "cross-site"
}

pure tailscale_decision(request: http.Request, context: Context) -> Decision {
  if context.transport != "unix" and !context.loopback {
    return Decision(ok: false, status: 401, message: "requests must arrive through tailscale serve on loopback")
  }
  let login = http.header(request, "tailscale-user-login")
  if login == null or login == "" {
    return Decision(ok: false, status: 401, message: "a Tailscale identity is required")
  }
  Decision(ok: true, status: 200, message: "")
}

pure gateway_decision(request: http.Request, secret: Str) -> Decision {
  if secret == "" { return Decision(ok: false, status: 503, message: "gateway identity is not configured") }
  guard let supplied = http.header(request, "stats-gateway-secret") else {
    return Decision(ok: false, status: 401, message: "gateway identity is required")
  }
  let matches = crypto.constant_time_equal(bytes.from_text(secret), bytes.from_text(supplied))
  let identity = http.header(request, "stats-tailnet-identity")
  let valid_identity = if let value = identity {
    value.count_chars() <= 512 and IDENTITY.matches(value)
  } else { false }
  if !matches or !valid_identity {
    return Decision(ok: false, status: 401, message: "gateway identity is required")
  }
  Decision(ok: true, status: 200, message: "")
}

pure authorize(request: http.Request, context: Context) -> Decision {
  if context.auth.kind == .Gateway { gateway_decision(request, context.auth.secret) } else { tailscale_decision(request, context) }
}

proc denied(decision: Decision) -> Result[http.Response, Error] {
  let code = if decision.status == 503 { "unavailable" } else { "unauthorized" }
  problem(decision.status, code, decision.message)
}

proc maintenance_state(database: Path) -> Result[Str, Error] {
  with db = sqlite.open(database, mode: .ReadOnly, busy_timeout: 1s)? {
    let rows = sqlite.rows(db, "SELECT state FROM stats_maintenance WHERE id = 1")?.require(List[StateRow])?
    if rows.is_empty() { "open" } else { rows[0].state }
  }?
}

proc maintenance_denial(database: Path, write: Bool) -> Result[http.Response?, Error] {
  let state = maintenance_state(database)?
  if state == "importing" {
    return Ok(problem(503, "maintenance", "an import is in progress", retry_after: 60)?)
  }
  if state == "fenced" and write {
    return Ok(problem(503, "maintenance", "writes are paused for maintenance", retry_after: 60)?)
  }
  Ok(null)
}

proc adapt(inner: transport.Response) -> http.Response {
  var headers: List[http.Header] = []
  if let delay = inner.retry_after_seconds {
    headers += [http.Header(name: "Retry-After", value: f"{delay}")]
  }
  http.Response(status: inner.status, media: inner.media, body: inner.body, headers: headers)
}

proc media_problem(request: http.Request) -> Str? {
  let media = (http.header(request, "content-type") ?? "").split(";")[0].trim().lower()
  if media != INGEST_MEDIA { return f"{INGEST_MEDIA} required" }
  if let encoding = http.header(request, "content-encoding") {
    if encoding.trim().lower() != "identity" { return "content encodings are not accepted" }
  }
  null
}

proc negotiated(request: http.Request, response: http.Response) -> Result[http.Response, Error] {
  if request.method != "GET" { return Ok(response) }
  if response.status != 200 and response.status != 304 { return Ok(response) }
  if response.status == 200 {
    let media = (response.media ?? "").split(";")[0].trim().lower()
    if media != HISTORY_MEDIA and media != "application/json" { return Ok(response) }
  }
  let headers = with_header(response.headers, "Vary", "Accept-Encoding")
  if response.status == 304 {
    return Ok(http.Response(status: 304, media: response.media, body: b"", headers: headers))
  }
  if let coding = assets.accepted_coding(http.header(request, "accept-encoding")) {
    let compressed = compression.compress(response.body, .Gzip)?
    return Ok(http.Response(status: 200, media: response.media, body: compressed, headers: with_header(headers, "Content-Encoding", coding)))
  }
  Ok(http.Response(status: 200, media: response.media, body: response.body, headers: headers))
}

proc finish(response: http.Response) -> http.Response {
  var headers = response.headers
  let security = [
    http.Header(name: "Content-Security-Policy", value: "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; font-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"),
    http.Header(name: "X-Content-Type-Options", value: "nosniff"),
    http.Header(name: "X-Frame-Options", value: "DENY"),
    http.Header(name: "Referrer-Policy", value: "no-referrer"),
    http.Header(name: "Permissions-Policy", value: "camera=(), microphone=(), geolocation=(), payment=()"),
  ]
  for item in security { headers = with_header(headers, item.name, item.value) }
  if !has_header(headers, "Cache-Control") { headers += [http.Header(name: "Cache-Control", value: "no-store")] }
  http.Response(status: response.status, media: response.media, body: response.body, headers: headers)
}

proc query_params(target: Str) -> List[Param] {
  let pieces = target.split("?")
  guard pieces.len() > 1 else { return [] }
  let params: List[Param] = collect {
    for item in pieces[1..].join("?").split("&") {
      continue when item == ""
      let pair = item.split("=")
      let raw_key = pair[0]
      let raw_value = pair[1..].join("=")
      let key = raw_key.percent_decode(plus_as_space: true) ?? raw_key
      let value = raw_value.percent_decode(plus_as_space: true) ?? raw_value
      yield Param(key: key, value: value)
    }
  }
  params
}

pure first_param(params: List[Param], name: Str) -> Str? {
  for item in params {
    if item.key == name { return item.value }
  }
  null
}

pure history_query(request: http.Request, now_ms: Int) -> Query? {
  return null when request.method != "GET"
  let target = request.target.split("?")
  let parts = SUMMARY_PATH.captures(target[0])
  return null when parts.is_empty()
  var range_value = null
  var kind = null
  var kinds = null
  var volume = null
  var from = null
  var to = null
  if target.len() > 1 {
    for item in target[1..].join("?").split("&") {
      continue when item == ""
      let pair = item.split("=")
      guard let key = pair[0].percent_decode(plus_as_space: true) else { continue }
      let raw = pair[1..].join("=")
      let value = raw.percent_decode(plus_as_space: true) ?? raw
      if key == "range" {
        if range_value == null { range_value = value }
      } else if key == "kind" {
        if kind == null { kind = value }
      } else if key == "kinds" {
        if kinds == null { kinds = value }
      } else if key == "volume" {
        if volume == null { volume = value }
      } else if key == "from" {
        if from == null { from = value }
      } else if key == "to" {
        if to == null { to = value }
      }
    }
  }
  guard let window = history_window.select(range_value, from, to, now_ms) else { return .InvalidWindow }
  let host = parts[1]
  if kinds != null {
    if kind != null { return .Host(host, .Reject("kind and kinds cannot be combined")) }
    var requested: List[history_frame.Kind] = []
    for name in kinds.split(",") {
      guard let value = name.require(history_frame.Kind) else { return .Host(host, .Reject("kinds must be supported history kinds")) }
      if !(value in requested) { requested += [value] }
    }
    if volume != null and volume != "1" { return .Host(host, .Reject("volume must be 1 and requires kinds")) }
    return .Host(host, .Read(window, .Bundle(requested, volume != null)))
  }
  guard let value = (kind ?? "summary").require(history_frame.Kind) else {
    return .Host(host, .Reject("range, from and to, or kind is not supported"))
  }
  if volume != null { return .Host(host, .Reject("volume must be 1 and requires kinds")) }
  .Host(host, .Read(window, .Single(value)))
}

proc host_exists(database: Path, host_id: Str) -> Result[Bool, Error] {
  with db = sqlite.open(database, mode: .ReadOnly, busy_timeout: 1s)? {
    db.begin()
    defer { if db.in_transaction() { db.rollback() } }
    maintenance.check(db, false)?
    let rows = sqlite.rows(db, "SELECT 1 AS present FROM hosts WHERE host_id = ?", [host_id])?.require(List[Exists])?
    db.commit()
    !rows.is_empty()
  }?
}

proc host_history_version(database: Path, host_id: Str) -> Result[Int, Error] {
  with db = sqlite.open(database, mode: .ReadOnly, busy_timeout: 1s)? {
    let rows = sqlite.rows(db, "SELECT version FROM host_history_versions WHERE host_id = ?", [host_id])?.require(List[CountVersion])?
    if rows.is_empty() { 0 } else { rows[0].version }
  }?
}

proc history_route(request: http.Request, context: Context) -> Result[http.Response, Error] {
  guard let parsed = history_query(request, context.now_ms) else { return problem(404, "not_found", "unsupported receiver route") }
  let host_id = match parsed {
    InvalidWindow => { return problem(400, "invalid_request", "range, from and to, or kind is not supported") }
    Host(id, _) => id
  }
  let selection = match parsed {
    Host(_, value) => value
    InvalidWindow => { fail "unreachable" }
  }
  guard host_exists(context.database, host_id)? else { return problem(404, "not_found", "host not found") }
  let selected = match selection {
    Reject(reason) => { return problem(400, "invalid_request", reason) }
    Read(window, families) => Chosen(window: window, families: families)
  }
  let with_volume = match selected.families { history.Single(_) => false, history.Bundle(_, include) => include }
  let kinds = match selected.families {
    history.Single(kind) => f"{kind}"
    history.Bundle(entries, _) => (entries |> map { |kind| f"{kind}" } |> collect()).join("+")
  }
  let kinds_key = if with_volume { kinds + "+volume" } else { kinds }
  let window_key = if let range = selected.window.range { f"range={range}" } else { f"from={selected.window.from_ms}&to={selected.window.to_ms}" }
  let version = host_history_version(context.database, host_id)?
  let etag = f"\"host:{host_id}:{version}:{window_key}&to={selected.window.to_ms}&res={selected.window.resolution}:{kinds_key}:stc1\""
  if assets.etag_matches(http.header(request, "if-none-match"), etag) {
    let headers = [http.Header(name: "ETag", value: etag)]
    return negotiated(request, http.Response(status: 304, media: null, body: b"", headers: headers))
  }
  let frame = history.read(context.database, host_id, context.now_ms, selected.window, selected.families)?
  let headers = [http.Header(name: "ETag", value: etag)]
  negotiated(request, http.Response(status: 200, media: HISTORY_MEDIA, body: frame, headers: headers))
}

proc probe_round(database: Path) -> Result[Int?, Error] {
  with db = sqlite.open(database, mode: .ReadOnly, busy_timeout: 1s)? {
    let rows = sqlite.rows(db, "SELECT completed_at_ms FROM service_probe_round WHERE id = 1")?.require(List[CompletedRow])?
    if rows.is_empty() { null } else { rows[0].completed_at_ms }
  }?
}

proc health(context: Context) -> Result[http.Response, Error] {
  var installation_ok = true
  var last_round: Int? = null
  match probe_round(context.database) {
    Ok(value) => { last_round = value }
    Err(_) => { installation_ok = false }
  }
  let metrics_ok = metrics.healthy(context.metrics_database)
  let probes_stale = last_round == null or context.now_ms - (last_round ?? 0) > 180000
  let probes_status = if probes_stale { "degraded" } else { "ok" }
  let overall = if !installation_ok or !metrics_ok { "down" } else if probes_stale { "degraded" } else { "ok" }
  let installation_check = if installation_ok { r"""{"status":"ok"}""" } else { r"""{"status":"down","detail":"unavailable"}""" }
  let metrics_check = if metrics_ok { r"""{"status":"ok"}""" } else { r"""{"status":"down","detail":"unavailable"}""" }
  let probes_check = if probes_stale { r"""{"status":"degraded","detail":"probe round stale"}""" } else { r"""{"status":"ok"}""" }
  var release_part = ""
  if let release = context.release {
    release_part = f""","release":{json.encode(release) ?? "\"\""}"""
  }
  let body = f"""{{"status":"{overall}","service":"stats"{release_part},"checks":{{"installation":{installation_check},"metrics":{metrics_check},"probes":{probes_check}}}}}"""
  let status = if overall == "down" { 503 } else { 200 }
  Ok(http.Response(status: status, media: "application/json", body: bytes.from_text(body), headers: []))
}

proc runtime_route(context: Context) -> Result[http.Response, Error] {
  let identity = runtime.Identity(
    release: context.release, sourceCommit: context.source_commit, node: "xsh",
    schemas: runtime.Schemas(installation: context.installation_version, applicationEvents: 1, observations: null),
  )
  let body = runtime.snapshot_json(context.state_path, context.database, context.metrics_database, identity, context.start_time_ms)?
  Ok(http.Response(status: 200, media: "application/json", body: bytes.from_text(body), headers: []))
}

pure parse_query_int(text: Str) -> Result[Int, Error] {
  let trimmed = text.trim()
  fail "invalid number" when trimmed == ""
  guard rx"\A[+-]?[0-9]+\z".matches(trimmed) else { fail "invalid number" }
  guard let value = trimmed.parse_int() else { fail "invalid number" }
  fail "invalid number" when value < -9007199254740991 or value > 9007199254740991
  Ok(value)
}

proc native_metrics_route(request: http.Request, context: Context) -> Result[http.Response, Error] {
  let params = query_params(request.target)
  let family = first_param(params, "family")
  let from_text = first_param(params, "from")
  let to_text = first_param(params, "to")
  let bad = problem(400, "invalid_request", "invalid native series window")
  guard let name = family else { return bad }
  guard from_text != null and to_text != null else { return bad }
  let parsed_from = match parse_query_int(from_text ?? "") {
    Ok(value) => value
    Err(_) => null
  }
  let parsed_to = match parse_query_int(to_text ?? "") {
    Ok(value) => value
    Err(_) => null
  }
  guard let from_ms = parsed_from else { return bad }
  guard let to_ms = parsed_to else { return bad }
  if from_ms < 0 or to_ms < from_ms { return bad }
  if !metrics.known_family(name) { return problem(400, "unknown_family", "unknown native metric family") }
  let body = metrics.series_json(context.metrics_database, name, from_ms, to_ms)?
  Ok(http.Response(status: 200, media: "application/json", body: bytes.from_text(body), headers: []))
}

proc ingest_route(request: http.Request, context: Context) -> Result[http.Response, Error] {
  if request.method != "POST" { return problem(405, "invalid_request", "POST required") }
  guard let token = bearer(request) else {
    log_ingest("unauthorized")
    return problem(401, "unauthorized", "a host bearer token is required")
  }
  if let media = media_problem(request) {
    log_ingest("invalid_request")
    return problem(415, "invalid_request", media)
  }
  if request.too_large {
    log_ingest("too_large")
    return problem(413, "too_large", "batch exceeds the body cap")
  }
  if let fence = maintenance_denial(context.database, true)? { return Ok(fence) }
  let batch = match wire.decode(request.body) {
    Ok(value) => value
    Err(frame_error.FrameError.UnknownVersion {message, ..}) => {
      log_ingest("unknown_version")
      return problem(400, "unknown_version", message)
    }
    Err(frame_error.FrameError.InvalidFrame {message, ..}) => {
      log_ingest("invalid_frame")
      return problem(400, "invalid_frame", message)
    }
    Err(frame_error.FrameError.InvalidBatch {message, ..}) => {
      log_ingest("invalid_batch")
      return problem(400, "invalid_batch", message)
    }
    Err(system_record.SystemError.InvalidBatch {..}) => {
      log_ingest("invalid_batch")
      return problem(400, "invalid_batch", "invalid system data")
    }
    Err(_) => {
      log_ingest("invalid_frame")
      return problem(400, "invalid_frame", "invalid or unsupported STB2 frame")
    }
  }
  let outcome = match storage.ingest(context.database, token, batch, context.now_ms) {
    Ok(value) => value
    Err(storage.StorageError.Unauthorized {..}) => {
      log_ingest_host(batch.host_id, "unauthorized")
      return problem(401, "unauthorized", "host credential rejected")
    }
    Err(storage.StorageError.RateLimited {..}) => {
      log_ingest_host(batch.host_id, "rate_limited")
      return problem(429, "rate_limited", "host request rate exceeded", retry_after: 60)
    }
    Err(maintenance.Denied.Importing {..}) => {
      return problem(503, "maintenance", "an import is in progress", retry_after: 60)
    }
    Err(maintenance.Denied.Fenced {..}) => {
      return problem(503, "maintenance", "writes are paused for maintenance", retry_after: 60)
    }
    Err(_) => {
      log_ingest_host(batch.host_id, "internal")
      return problem(500, "internal", "internal error")
    }
  }
  if outcome.accepted + outcome.duplicates == 0 {
    let code = if outcome.rejected.is_empty() { "invalid_sample" } else { f"{outcome.rejected[0].code}" }
    let rejected_parts = outcome.rejected |> map { |item|
      f"""{{"seq":{json.encode(item.seq) ?? "\"\""},"code":{json.encode(f"{item.code}") ?? "\"\""}}}"""
    } |> collect()
    let body = f"""{{"error":{{"code":{json.encode(code) ?? "\"\""},"message":"no samples were accepted"}},"rejected":[{rejected_parts.join(",")}]}}"""
    return Ok(http.Response(status: 400, media: "application/json", body: bytes.from_text(body), headers: []))
  }
  let ack = wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)?
  Ok(http.Response(status: 200, media: "application/vnd.stats.ingest-ack.v2", body: ack, headers: []))
}

proc deploy_authorized(database: Path, name: Str, token: Str) -> Result[Bool, Error] {
  let digest = hash.sha256(bytes.from_text(token)).hex()
  with db = sqlite.open(database, mode: .ReadOnly, busy_timeout: 1s)? {
    let rows = sqlite.rows(db, "SELECT token_hash FROM services WHERE name = ?", [name])?.require(List[ServiceToken])?
    if rows.is_empty() { false } else { crypto.constant_time_equal(bytes.from_text(rows[0].token_hash), bytes.from_text(digest)) }
  }?
}

proc deploy_route(request: http.Request, context: Context, name: Str) -> Result[http.Response, Error] {
  guard let token = bearer(request) else {
    log_marker("unauthorized")
    return problem(401, "unauthorized", "a service deploy token is required")
  }
  if cross_site(request) {
    log_marker("forbidden")
    return problem(403, "forbidden", "cross-origin request")
  }
  if !is_json(request) {
    log_marker("unsupported_media_type")
    return problem(415, "unsupported_media_type", "application/json required")
  }
  if request.too_large or request.body.len() > MAX_MARKER_BODY {
    log_marker("too_large")
    return problem(413, "too_large", "marker exceeds the body cap")
  }
  let authorized = match deploy_authorized(context.database, name, token) {
    Ok(value) => value
    Err(_) => false
  }
  if !authorized {
    log_marker("unauthorized")
    return problem(401, "unauthorized", "deploy credential rejected")
  }
  problem(501, "not_implemented", "deploy marker route is not implemented")
}

proc observe_token_state(database: Path, service: Str, token: Str) -> Result[Int, Error] {
  let digest = hash.sha256(bytes.from_text(token)).hex()
  with db = sqlite.open(database, mode: .ReadOnly, busy_timeout: 1s)? {
    let rows = sqlite.rows(db, "SELECT ingest_token_hash FROM services WHERE name = ?", [service])?.require(List[ServiceIngest])?
    if rows.is_empty() { 0 } else if let stored = rows[0].ingest_token_hash {
      if crypto.constant_time_equal(bytes.from_text(stored), bytes.from_text(digest)) { 1 } else { 0 }
    } else { 0 }
  }?
}

proc observe_ingest_route(request: http.Request, context: Context, service: Str) -> Result[http.Response, Error] {
  if request.method != "POST" { return problem(405, "invalid_request", "POST required") }
  guard let token = bearer(request) else {
    return problem(401, "unauthorized", "a service ingest token is required")
  }
  let state = match observe_token_state(context.database, service, token) {
    Ok(value) => value
    Err(_) => 2
  }
  if state == 2 { return problem(503, "unavailable", "the ingest credential cannot be checked now") }
  if state == 0 { return problem(401, "unauthorized", "ingest credential rejected") }
  if !is_json(request) { return problem(415, "unsupported_media_type", "application/json required") }
  if request.too_large or request.body.len() > MAX_OBSERVE_BODY { return problem(413, "too_large", "batch exceeds the body cap") }
  problem(501, "not_implemented", "observation ingest route is not implemented")
}

proc api_route(request: http.Request, context: Context, suffix: Str) -> Result[http.Response, Error] {
  if suffix == "/runtime" {
    if request.method != "GET" { return problem(405, "invalid_request", "GET required") }
    return runtime_route(context)
  }
  if !API_SUFFIX.matches(suffix) { return problem(404, "not_found", "unknown API route") }
  if request.method == "POST" and API_MARKER_SUFFIX.matches(suffix) {
    return problem(405, "invalid_request", "post deploy markers to /ingest/services/NAME/deployments")
  }
  if request.method == "POST" and (suffix == "/admin/hosts" or suffix == "/admin/services" or HOST_RETIRE_SUFFIX.matches(suffix)) and !is_json(request) {
    return problem(415, "unsupported_media_type", "application/json required")
  }
  if request.method == "PATCH" and (suffix.starts_with("/admin/services/") or suffix.starts_with("/admin/hosts/")) and !is_json(request) {
    return problem(415, "unsupported_media_type", "application/json required")
  }
  if let fence = maintenance_denial(context.database, request.method != "GET" and request.method != "HEAD")? { return Ok(fence) }
  if request.method == "GET" {
    let path = request.path
    if path == "/api/v1/hosts" {
      let inner = host_list.response(context.database, request.target, context.now_ms)?
      return negotiated(request, adapt(inner))
    }
    let host = HOST_PATH.captures(path)
    if !host.is_empty() {
      let inner = host_details.response(context.database, host[1], host[2] == "system")?
      return negotiated(request, adapt(inner))
    }
    if SUMMARY_PATH.matches(path) { return history_route(request, context) }
    if path == "/api/v1/services" {
      let inner = service_list.response(context.database, request.target, context.now_ms)?
      return negotiated(request, adapt(inner))
    }
    if service_detail.matches(path) {
      let inner = service_detail.response(context.database, request.target, context.now_ms)?
      return negotiated(request, adapt(inner))
    }
  }
  problem(501, "not_implemented", "route is not implemented")
}

proc observe_route(request: http.Request, context: Context, path: Str) -> Result[http.Response, Error] {
  if path == "/api/observe/stats-infra/metrics/native" {
    if request.method != "GET" { return problem(405, "invalid_request", "GET required") }
    let decision = authorize(request, context)
    if !decision.ok { return denied(decision) }
    return native_metrics_route(request, context)
  }
  let decision = authorize(request, context)
  if !decision.ok { return denied(decision) }
  if request.method != "GET" {
    let write = request.method == "POST" and rx"\A/api/observe/[a-z][a-z0-9-]{0,31}/issues/[0-9a-f]{64}/state\z".matches(path)
    if !write { return problem(405, "invalid_request", "method not allowed") }
    if http.header(request, "origin") != request.origin { return problem(403, "forbidden", "cross-origin request") }
  }
  problem(501, "not_implemented", "observation route is not implemented")
}

proc route(request: http.Request, context: Context) -> Result[http.Response, Error] {
  let path = request.path
  if path == "/health" and request.method == "GET" { return health(context) }
  if path == "/ingest/v1/batches" {
    log_ingest("gone")
    return problem(410, "gone", "this ingest protocol was removed; upgrade the agent to one that posts to /ingest/v2/batches")
  }
  if path == "/ingest/v2/batches" { return ingest_route(request, context) }
  if path.starts_with("/ingest/observe/") {
    let route_match = OBSERVE_BATCH.captures(path)
    if route_match.is_empty() { return problem(404, "not_found", "unknown ingest route") }
    return observe_ingest_route(request, context, route_match[1])
  }
  if request.method == "POST" {
    let marker = SERVICE_MARKER.captures(path)
    if !marker.is_empty() { return deploy_route(request, context, marker[1]) }
  }
  if path.starts_with(OBSERVE_PREFIX + "/") {
    return observe_route(request, context, path)
  }
  if path.starts_with("/api/v1/") {
    let decision = authorize(request, context)
    if !decision.ok { return denied(decision) }
    if cross_site(request) { return problem(403, "forbidden", "cross-origin request") }
    return api_route(request, context, path[7..])
  }
  if request.method != "GET" and request.method != "HEAD" { return problem(405, "invalid_request", "method not allowed") }
  let decision = authorize(request, context)
  if !decision.ok { return denied(decision) }
  let page = path == "/" or path == "/services" or PAGE_HOST.matches(path) or PAGE_SERVICE.matches(path)
  if page { return problem(501, "not_implemented", "page routes are not implemented") }
  let asset = assets.serve(context.assets_dir, request)?
  let cache = if path.starts_with("/assets/") and asset.status < 400 { ASSET_CACHE } else { "no-store" }
  let headers = with_header(asset.headers, "Cache-Control", cache)
  Ok(http.Response(status: asset.status, media: asset.media, body: asset.body, headers: headers))
}

## Handle one parsed request after transport framing.
export proc handle(request: http.Request, context: Context) -> Result[http.Response, Error] {
  let response = match route(request, context) {
    Ok(value) => value
    Err(error) => {
      if error is maintenance.Denied.Importing {
        return Ok(finish(problem(503, "maintenance", "an import is in progress", retry_after: 60)?))
      }
      if error is maintenance.Denied.Fenced {
        return Ok(finish(problem(503, "maintenance", "writes are paused for maintenance", retry_after: 60)?))
      }
      log_failed(request.method, request.path, error.message)
      return Ok(finish(problem(500, "internal", "internal error")?))
    }
  }
  Ok(finish(response))
}

## Build the secured response for a request whose framing was invalid.
export proc framing_error() -> Result[http.Response, Error] {
  Ok(finish(problem(400, "invalid_request", "invalid request framing")?))
}

## Retain observation stores; the observation route lane joins here.
export proc retain_observations(database: Path, now_ms: Int) -> Result[Int, Error] {
  Ok(0)
}
