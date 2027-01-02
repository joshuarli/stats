##! Single observe route entry over a parsed request, opened store, service registration and clock.
use observe_codec
use observe_failures
use observe_frames
use observe_grouping
use observe_http
use observe_incident
use observe_model
use observe_store
use observe_telemetry
use observe_workloads

## One already decoded query parameter.
export type QueryParam = {key: Str, value: Str}
## One parsed request; the caller has already checked authentication, service existence and CSRF.
export type ParsedRequest = {method: Str, path: Str, query: List[QueryParam], content_type: Str?, content_length: Int?, body: Str}
## Registered service facts needed by reads.
export type ServiceRegistration = {name: Str, expectedProducers: Int?, finite: Bool}
## Clock values for one request; `monotonic` reads nanoseconds.
export type RouteClock = {nowMs: Int, monotonic: proc() -> Int}
## Response values returned to the caller, which applies security headers and compression.
export type RouteResponse = {status: Int, headers: Map[Str], body: Str?}

error RequestProblem = Bad(message: Str)
type PageArgs = {cursor: Str?, limit: Int?}

const STATE_PATH = rx"^/issues/([0-9a-f]{64})/state$"
const ISSUE_PATH = rx"^/issues/([^/]+)$"
const OCCURRENCES_PATH = rx"^/issues/([^/]+)/occurrences$"
const MILLIS = rx"^[0-9]{1,16}$"
const PAGE_LIMIT = rx"^[0-9]{1,3}$"
const EXTERNAL_LIMIT = rx"^[0-9]{1,4}$"
const PRODUCER = rx"^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$"

pure bad(message: Str) -> RequestProblem { RequestProblem.Bad(message:) }

pure normalize_json_number(token: Str) -> Str {
  if token.find("e") != null or token.find("E") != null { return token }
  guard let dot = token.find(".") else { return token }
  let fraction = token[dot + 1..]
  if fraction == "" { return token }
  for char in fraction {
    if char != "0" { return token }
  }
  let whole = token[0..dot]
  if whole == "-0" { return "0" }
  whole
}

pure node_json_text(text: Str) -> Str {
  var out: List[Str] = []
  let length = text.count_chars()
  var index = 0
  while index < length {
    let char = text[index..index + 1]
    if char == "\"" {
      out += [char]
      index += 1
      while index < length {
        let inner = text[index..index + 1]
        out += [inner]
        index += 1
        if inner == "\\" and index < length {
          out += [text[index..index + 1]]
          index += 1
        } else if inner == "\"" {
          break
        }
      }
    } else if char == "-" or (char >= "0" and char <= "9") {
      var end = index
      while end < length {
        let part = text[end..end + 1]
        if (part >= "0" and part <= "9") or part == "." or part == "e" or part == "E" or part == "+" or part == "-" { end += 1 } else { break }
      }
      out += [normalize_json_number(text[index..end])]
      index = end
    } else {
      out += [char]
      index += 1
    }
  }
  out.join("")
}

proc node_json(value: Any) -> Result[Str, Error] {
  Ok(node_json_text(json.encode(value)?))
}

pure json_response(status: Int, body: Str) -> RouteResponse {
  RouteResponse(status:, headers: {"Content-Type": "application/json", "Cache-Control": "no-store"}, body:)
}

proc json_value(status: Int, value: Any) -> Result[RouteResponse, Error] {
  Ok(json_response(status, node_json(value)?))
}

proc failure(status: Int, code: Str, message: Str) -> Result[RouteResponse, Error] {
  var inner: Map[Any] = {code: code, message: message}
  var outer: Map[Any] = {error: inner}
  Ok(json_response(status, node_json(outer)?))
}

pure empty_response(status: Int) -> RouteResponse {
  RouteResponse(status:, headers: {}, body: null)
}

proc params(query: List[QueryParam], allowed: List[Str]) -> Result[Map[Str], Error] {
  var values: Map[Str] = {}
  for item in query {
    if !(item.key in allowed) or item.key in values {
      return Err(bad(f"unexpected query parameter {item.key}"))
    }
    values[item.key] = item.value
  }
  Ok(values)
}

proc page_args(values: Map[Str]) -> Result[PageArgs, Error] {
  var cursor: Str? = null
  var limit: Int? = null
  if "cursor" in values {
    let value = values.get("cursor") ?? ""
    if !observe_model.CURSOR.matches(value) { return Err(bad("invalid cursor")) }
    cursor = value
  }
  if "limit" in values {
    let raw = values.get("limit") ?? ""
    let parsed = raw.parse_int_decimal() ?? 0
    if !PAGE_LIMIT.matches(raw) or parsed < 1 or parsed > observe_model.MAX_PAGE_SIZE {
      return Err(bad("invalid limit"))
    }
    limit = parsed
  }
  Ok(PageArgs(cursor:, limit:))
}

proc milliseconds(values: Map[Str], key: Str) -> Result[Int?, Error] {
  if !(key in values) { return Ok(null) }
  let raw = values.get(key) ?? ""
  if !MILLIS.matches(raw) { return Err(bad(f"invalid {key}")) }
  let parsed = raw.parse_int_decimal() ?? 0
  Ok(parsed)
}

proc issue_state(text: Str) -> Result[Str, Error] {
  if text == "open" or text == "resolved" { return Ok(text) }
  Err(bad("state must be open or resolved"))
}

proc read_state(request: ParsedRequest) -> Result[Str, Error] {
  if !observe_http.starts_json(request.content_type) { return Err(bad("application/json required")) }
  if request.body.byte_len() > observe_http.MAX_OBSERVE_BODY_BYTES { return Err(bad("body too large")) }
  let decoded = json.decode(request.body)
  if decoded is Err(_) { return Err(bad("body must be valid JSON")) }
  let body = decoded?
  guard let obj = observe_model.map_of(body) else {
    if let items = observe_model.list_of(body) {
      if items.is_empty() { return Err(bad("state must be open or resolved")) }
      return Err(bad("body must be {\"state\": ...}"))
    }
    return Err(bad("body must be {\"state\": ...}"))
  }
  for key in obj.keys() {
    if key != "state" { return Err(bad("body must be {\"state\": ...}")) }
  }
  let state_text = observe_model.text_of(obj.get("state") ?? null)
  if state_text == null { return Err(bad("state must be open or resolved")) }
  issue_state(state_text ?? "")
}

proc with_latest_issue(db: SqliteDb, now_ms: Int, issue: observe_store.IssueSummary) -> Result[observe_store.IssueSummary, Error] {
  let frames = observe_store.latest_frames(db, now_ms, issue.fingerprint)?
  let frame: Str? = if let found = observe_grouping.representative_frame(frames) { found } else { issue.frame }
  Ok(observe_store.IssueSummary(fingerprint: issue.fingerprint, name: issue.name, operation: issue.operation, frame:, state: issue.state, occurrences: issue.occurrences, retainedOccurrences: issue.retainedOccurrences, countExact: issue.countExact, firstAtMs: issue.firstAtMs, lastAtMs: issue.lastAtMs, lastVersion: issue.lastVersion, versions: issue.versions, firstVersion: issue.firstVersion))
}

proc with_latest_page(db: SqliteDb, now_ms: Int, page: observe_store.IssuePage) -> Result[observe_store.IssuePage, Error] {
  var items: List[observe_store.IssueSummary] = []
  for item in page.items { items += [with_latest_issue(db, now_ms, item)?] }
  Ok(observe_store.IssuePage(items:, next: page.next))
}

proc external_read_value(read: observe_store.ExternalRead) -> Result[Map[Any], Error] {
  var events: List[Any] = []
  for record in read.events {
    var item: Map[Any] = {eventId: record.eventId, service: record.service, receivedAtMs: record.receivedAtMs, provenance: record.provenance}
    item["event"] = json.decode(record.payload)?
    events += [item]
  }
  var root: Map[Any] = {events: events, removedThroughMs: read.removedThroughMs}
  if let frames = read.frames {
    var items: List[Any] = []
    for frame in frames {
      var item: Map[Any] = {service: frame.service, receivedAtMs: frame.receivedAtMs, provenance: frame.provenance}
      item["frame"] = json.decode(frame.payload)?
      items += [item]
    }
    root["frames"] = items
  }
  root
}

proc operations_value(window: observe_store.ExternalOperationsWindow) -> Result[Map[Any], Error] {
  var root: Map[Any] = {fromMs: window.fromMs, toMs: window.toMs, operations: window.operations}
  if let frames = window.frames { root["frames"] = frames }
  root
}

proc telemetry_value(telemetry: observe_telemetry.ApplicationTelemetry) -> Result[Map[Any], Error] {
  var recent: List[Any] = []
  for record in telemetry.recent {
    var item: Map[Any] = {eventId: record.eventId, service: record.service, receivedAtMs: record.receivedAtMs, provenance: record.provenance}
    item["event"] = json.decode(record.payload)?
    recent += [item]
  }
  var root: Map[Any] = {provenance: telemetry.provenance, fromMs: telemetry.fromMs, toMs: telemetry.toMs, stepMs: telemetry.stepMs, totals: telemetry.totals, openIssues: telemetry.openIssues, buckets: telemetry.buckets, operations: telemetry.operations, moreOperations: telemetry.moreOperations, recent: recent, moreRecent: telemetry.moreRecent}
  root
}

proc workload_query(values: Map[Str]) -> Result[observe_workloads.WorkloadQuery, Error] {
  let by = match values.get("by") { Ok(found) => found, Err(_) => "" }
  var valid_by = false
  for grouping in observe_model.WORKLOAD_GROUPINGS { if grouping == by { valid_by = true } }
  if !valid_by { return Err(bad("by must be one of host, release, backend, operation, outcome")) }
  var host: Str? = null
  var release: Str? = null
  var backend: Str? = null
  var operation: Str? = null
  var outcome: Str? = null
  if "host" in values {
    let value = values.get("host") ?? ""
    if !observe_model.HOST.matches(value) { return Err(bad("invalid host")) }
    host = value
  }
  if "release" in values {
    let value = values.get("release") ?? ""
    if !observe_model.RELEASE.matches(value) { return Err(bad("invalid release")) }
    release = value
  }
  if "backend" in values {
    let value = values.get("backend") ?? ""
    if value != observe_model.ANY_BACKEND and !(value in observe_model.WORKLOAD_BACKENDS) { return Err(bad("invalid backend")) }
    backend = value
  }
  if "operation" in values {
    let value = values.get("operation") ?? ""
    if !observe_model.OPERATION.matches(value) { return Err(bad("invalid operation")) }
    operation = value
  }
  if "outcome" in values {
    let value = values.get("outcome") ?? ""
    if !observe_model.OUTCOME.matches(value) { return Err(bad("invalid outcome")) }
    outcome = value
  }
  let from_ms = milliseconds(values, "from")?
  let to_ms = milliseconds(values, "to")?
  Ok(observe_workloads.WorkloadQuery(fromMs: from_ms, toMs: to_ms, by:, filter: observe_workloads.WorkloadFilter(host:, release:, backend:, operation:, outcome:)))
}

pure milliseconds_text(nanoseconds: Int) -> Str {
  (nanoseconds.float() / 1000000.0).format(precision: 3)
}

proc dispatch(request: ParsedRequest, db: SqliteDb, registration: ServiceRegistration, clock: RouteClock) -> Result[RouteResponse, Error] {
  let service = registration.name
  let now_ms = clock.nowMs
  if request.path == "/ingest/observe/v1/batches" {
    if request.method != "POST" { return failure(405, "invalid_request", "method not allowed") }
    let _ = params(request.query, [])?
    if !observe_http.starts_json(request.content_type) { return failure(415, "unsupported_media_type", "application/json required") }
    if let declared = request.content_length {
      if declared > observe_model.MAX_BATCH_BYTES { return failure(413, "too_large", f"batch exceeds {observe_model.MAX_BATCH_BYTES} bytes") }
    }
    if request.body.byte_len() > observe_model.MAX_BATCH_BYTES { return failure(413, "too_large", f"batch exceeds {observe_model.MAX_BATCH_BYTES} bytes") }
    let decoded = match observe_codec.decode_batch(request.body, service, now_ms) {
      Ok(batch) => batch
      Err(observe_model.DecodeError.Refused {code, message}) => { return failure(400, code, message) }
      Err(_) => { return failure(400, "invalid_request", "invalid batch") }
    }
    let received = observe_failures.receive_events(service, decoded.events)
    let result = observe_store.ingest_external(db, service, received, now_ms, decoded.intervals, decoded.producer)?
    if !result.ok {
      let code = result.code ?? ""
      if code == "rate_limited" { return failure(429, code, "too many batches in this minute") }
      if code == "event_conflict" { return failure(409, code, "an event id or interval frame was already stored with different content") }
      if code == "expired_event" { return failure(400, code, "an unknown event is no newer than events already removed from this service") }
    }
    var accepted_map: Map[Any] = {accepted: result.accepted, duplicate: result.duplicate}
    return json_value(if result.accepted > 0 { 202 } else { 200 }, accepted_map)
  }
  if request.method == "POST" {
    let matched = STATE_PATH.captures(request.path)
    if matched.is_empty() { return failure(405, "invalid_request", "method not allowed") }
    let _ = params(request.query, [])?
    let state = read_state(request)?
    let updated = observe_store.set_issue_state(db, now_ms, matched[1], state)?
    if updated { return Ok(empty_response(204)) }
    return failure(404, "not_found", "issue not found")
  }
  if request.method != "GET" { return failure(405, "invalid_request", "method not allowed") }
  if request.path == "/issues" {
    let values = params(request.query, ["state", "introducedIn", "cursor", "limit"])?
    let page = page_args(values)?
    var state: Str? = null
    if "state" in values { state = issue_state(values.get("state") ?? "")? }
    var introduced: Str? = null
    if "introducedIn" in values {
      let value = values.get("introducedIn") ?? ""
      if !observe_model.RELEASE.matches(value) { return Err(bad("invalid version")) }
      introduced = value
    }
    let listed = observe_store.list_issues(db, now_ms, state, introduced, null, page.cursor, page.limit)?
    let result = with_latest_page(db, now_ms, listed)?
    return json_value(200, result)
  }
  let issue_match = ISSUE_PATH.captures(request.path)
  if !issue_match.is_empty() {
    let fingerprint = issue_match[1]
    if !observe_model.FINGERPRINT.matches(fingerprint) { return Err(bad("invalid issue id")) }
    let _ = params(request.query, [])?
    let issue = observe_store.read_issue(db, now_ms, fingerprint)?
    if issue == null { return failure(404, "not_found", "issue not found or expired") }
    let updated = with_latest_issue(db, now_ms, issue ?? observe_store.IssueSummary(fingerprint:, name: "", operation: null, frame: null, state: "open", occurrences: 0, retainedOccurrences: 0, countExact: false, firstAtMs: 0, lastAtMs: 0, lastVersion: null, versions: 0, firstVersion: null))?
    return json_value(200, updated)
  }
  let occurrence_match = OCCURRENCES_PATH.captures(request.path)
  if !occurrence_match.is_empty() {
    let fingerprint = occurrence_match[1]
    if !observe_model.FINGERPRINT.matches(fingerprint) { return Err(bad("invalid issue id")) }
    let values = params(request.query, ["cursor", "limit"])?
    let page = page_args(values)?
    let result = observe_store.issue_occurrences(db, now_ms, fingerprint, page.cursor, page.limit)?
    return json_value(200, result)
  }
  if request.path == "/external/telemetry" or request.path == "/external/telemetry/summary" {
    let values = params(request.query, ["from", "to"])?
    let from_ms = milliseconds(values, "from")?
    let to_ms = milliseconds(values, "to")?
    if request.path == "/external/telemetry" {
      let telemetry = observe_telemetry.read_application_telemetry(db, service, now_ms, from_ms, to_ms)?
      return json_value(200, telemetry_value(telemetry)?)
    }
    let started = clock.monotonic()
    let result = observe_telemetry.read_application_summary_timed(db, service, now_ms, from_ms, to_ms, clock.monotonic)?
    let store_ns = clock.monotonic() - started
    let encoding = clock.monotonic()
    let body = node_json(result.data)?
    let encode_ns = clock.monotonic() - encoding
    let timing = f"app-store;dur={milliseconds_text(store_ns)}, app-query;dur={milliseconds_text(result.queryNs)}, app-issues;dur={milliseconds_text(result.issuesNs)}, app-read;dur={milliseconds_text(result.readNs)}, app-encode;dur={milliseconds_text(encode_ns)}"
    return Ok(RouteResponse(status: 200, headers: {"Content-Type": "application/json", "Cache-Control": "no-store", "Server-Timing": timing}, body:))
  }
  if request.path == "/external/producers" {
    let _ = params(request.query, [])?
    let producers = observe_store.read_external_producers(db, service, now_ms)?
    return json_value(200, producers)
  }
  if request.path == "/external/incident" {
    let _ = params(request.query, [])?
    let incident = observe_incident.read_incident(db, service, now_ms, registration.expectedProducers, registration.finite)?
    return json_value(200, incident)
  }
  if request.path == "/external/operations" {
    let values = params(request.query, ["from", "to"])?
    let from_ms = milliseconds(values, "from")?
    let to_ms = milliseconds(values, "to")?
    let window = observe_telemetry.summarize_external_operations(db, service, now_ms, from_ms, to_ms)?
    return json_value(200, operations_value(window)?)
  }
  if request.path == "/external/workloads" {
    let values = params(request.query, ["from", "to", "by", "host", "release", "backend", "operation", "outcome"])?
    let query = workload_query(values)?
    let result = observe_workloads.read_workloads(db, service, now_ms, query)?
    return json_value(200, result)
  }
  if request.path == "/external" {
    let values = params(request.query, ["from", "to", "limit", "frames"])?
    let from_ms = milliseconds(values, "from")?
    let to_ms = milliseconds(values, "to")?
    var limit: Int? = null
    if "limit" in values {
      let raw = values.get("limit") ?? ""
      let parsed = raw.parse_int_decimal() ?? 0
      if !EXTERNAL_LIMIT.matches(raw) or parsed < 1 or parsed > 5000 { return Err(bad("invalid limit")) }
      limit = parsed
    }
    var include_frames = true
    if "frames" in values {
      if (values.get("frames") ?? "") != "0" { return Err(bad("invalid frames")) }
      include_frames = false
    }
    let read = observe_store.read_external_events(db, service, now_ms, from_ms, to_ms, limit, include_frames)?
    return json_value(200, external_read_value(read)?)
  }
  failure(404, "not_found", "unknown observe route")
}

## Handles one observe route; the caller owns authentication, service existence, CSRF and opening the store.
export proc handle(request: ParsedRequest, db: SqliteDb, registration: ServiceRegistration, clock: RouteClock) -> Result[RouteResponse, Error] {
  match dispatch(request, db, registration, clock) {
    Ok(response) => Ok(response)
    Err(error) => match error {
      RequestProblem.Bad {message} => failure(400, "invalid_request", message)
      observe_model.StoreError.Invalid {message} => {
        if message in ["invalid time window", "invalid cursor", "invalid page size", "application telemetry exceeds exact numeric bounds"] {
          failure(400, "invalid_request", message)
        } else {
          failure(500, "internal", "internal error")
        }
      }
      else => failure(500, "internal", "internal error")
    }
  }
}
