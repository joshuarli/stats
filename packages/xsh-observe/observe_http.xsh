##! Observe dispatch decisions shared with the HTTP caller and browser journey admission.
use observe_model

## Path prefix of observe API routes.
export const OBSERVE_PREFIX = "/api/observe"
## Maximum body bytes accepted for an issue state mutation.
export const MAX_OBSERVE_BODY_BYTES = 256
## Service-relative route for an observe ingest batch.
export const INGEST_BATCH_PATH = "/ingest/observe/v1/batches"
## Error message when an observed service is not registered.
export const UNKNOWN_SERVICE_MESSAGE = "unknown observed service"
## Error message when an ingest request omits its bearer token.
export const INGEST_TOKEN_REQUIRED_MESSAGE = "a service ingest token is required"
## Error message when ingest credentials cannot be checked now.
export const INGEST_UNAVAILABLE_MESSAGE = "the ingest credential cannot be checked now"
## Error message when ingest credentials are rejected.
export const INGEST_REJECTED_MESSAGE = "ingest credential rejected"
const SUMMARY_PATH = rx"^/api/observe/[a-z][a-z0-9-]{0,31}/external/telemetry/summary$"
const API_SERVICE = rx"^/api/observe/([a-z][a-z0-9-]{0,31})(?:/|$)"
const API_ROUTE = rx"^/api/observe/[a-z][a-z0-9-]{0,31}(/.*)$"
const INGEST_SERVICE = rx"^/ingest/observe/v1/([a-z][a-z0-9-]{0,31})/batches$"
const STATE_PATH = rx"^/api/observe/[a-z][a-z0-9-]{0,31}/issues/[0-9a-f]{64}/state$"
const ASSET = rx"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"
const TIMING = rx"^(app-[a-z]+);dur=([0-9]+(?:\.[0-9]{1,3})?)$"
const PHASES = ["bootstrap_us", "fetch_us", "body_us", "decode_us", "health_us", "render_us", "dispatch_us", "store_us", "query_us", "issues_us", "read_us", "encode_us", "total_us"]
const JOURNEY_KEYS = ["schemaVersion", "source", "range", "cache", "outcome", "startedAtMs", "durationMs", "trace", "work", "asset", "dropped"]

## Browser journey trace pair.
export type JourneyTrace = {traceId: Str, spanId: Str}
## Browser-supplied journey record accepted by the UI journey route.
export type BrowserJourney = {schemaVersion: Int, source: Str, range: Str, cache: Bool, outcome: Str, startedAtMs: Int, durationMs: Float, trace: JourneyTrace, work: Map[Int], asset: Str, dropped: Int}

## Service slug in an observe API path, when present.
export pure api_service(path: Str) -> Str? {
  let parts = API_SERVICE.captures(path)
  if parts.is_empty() { return null }
  parts[1]
}

## Service-relative observe API path, when the caller has matched a service slug.
export pure api_route_path(path: Str) -> Str? {
  let parts = API_ROUTE.captures(path)
  if parts.is_empty() { return null }
  parts[1]
}

## Service slug in an observe ingest batch path, when present.
export pure ingest_service(path: Str) -> Str? {
  let parts = INGEST_SERVICE.captures(path)
  if parts.is_empty() { return null }
  parts[1]
}

## True for a trailing observe summary path.
export pure is_summary_path(path: Str) -> Bool {
  SUMMARY_PATH.matches(path)
}

## Body cap for an observe write route, or null when the route rejects the method.
export pure state_write_cap(method: Str, path: Str) -> Int? {
  if method == "POST" and STATE_PATH.matches(path) { return MAX_OBSERVE_BODY_BYTES }
  null
}

## True when a write request is cross-site.
export pure cross_site_write(method: Str, origin: Str?, url_origin: Str, sec_fetch_site: Str?) -> Bool {
  if method == "GET" or method == "HEAD" or method == "OPTIONS" { return false }
  if let value = origin { if value != url_origin { return true } }
  sec_fetch_site == "cross-site"
}

## True when a content-type names JSON before any parameters.
export pure is_json_content_type(content_type: Str?) -> Bool {
  guard let value = content_type else { return false }
  value.split(";")[0].trim().lower() == "application/json"
}

## Parses a JSON content type check used by the ingest and state routes.
export pure starts_json(content_type: Str?) -> Bool {
  guard let value = content_type else { return false }
  value.lower().starts_with("application/json")
}

## Negotiates br or gzip from an Accept-Encoding header.
export pure accepted_coding(header: Str?) -> Str? {
  guard let value = header else { return null }
  var weights: Map[Float] = {}
  for part in value.split(",") {
    let pieces = part.trim().lower().split(";")
    let coding = pieces[0].trim()
    var quality: Float? = null
    if pieces.len() > 1 {
      for parameter in pieces[1..] {
        let text = parameter.trim()
        if text.starts_with("q=") and quality == null {
          quality = text[2..].parse_float() ?? 0.0
        }
      }
    }
    weights[coding] = quality ?? 1.0
  }
  if (weights.get("br") ?? weights.get("*") ?? 0.0) > 0.0 { return "br" }
  if (weights.get("gzip") ?? weights.get("*") ?? 0.0) > 0.0 { return "gzip" }
  null
}

## Reads bounded application Server-Timing values in microseconds.
export pure read_timings(header: Str?) -> Map[Int] {
  var work: Map[Int] = {}
  guard let value = header else { return work }
  if value.count_chars() > 512 { return work }
  let names: Map[Str] = {"app-dispatch": "dispatch_us", "app-store": "store_us", "app-query": "query_us", "app-issues": "issues_us", "app-read": "read_us", "app-encode": "encode_us", "app-total": "total_us"}
  for entry in value.split(",") {
    let parts = TIMING.captures(entry.trim())
    if parts.is_empty() { continue }
    let name = match names.get(parts[1]) {
      Ok(found) => found
      Err(_) => ""
    }
    if name == "" { continue }
    let us = ((parts[2].parse_float() ?? 0.0) * 1000.0).round() ?? -1
    if us >= 0 and us <= 86400000000 { work[name] = us }
  }
  work
}

## Validates a browser observation, rejecting arbitrary fields and forged traces.
export pure decode_browser_journey(value: Any, now_ms: Int) -> BrowserJourney? {
  guard let obj = observe_model.map_of(value) else { return null }
  if obj.keys().len() != 11 { return null }
  for key in obj.keys() {
    if !(key in JOURNEY_KEYS) { return null }
  }
  guard let schema = observe_model.int_of(obj.get("schemaVersion") ?? null) else { return null }
  if schema != 1 { return null }
  guard let source = observe_model.text_of(obj.get("source") ?? null) else { return null }
  if !(source in ["navigation", "range", "refresh"]) { return null }
  guard let range = observe_model.text_of(obj.get("range") ?? null) else { return null }
  if !(range in ["1h", "6h", "24h", "7d", "30d"]) { return null }
  guard let outcome = observe_model.text_of(obj.get("outcome") ?? null) else { return null }
  if !(outcome in ["ok", "error", "cancelled"]) { return null }
  guard let cache = observe_model.bool_of(obj.get("cache") ?? null) else { return null }
  guard let started = observe_model.safe_int(obj.get("startedAtMs") ?? null) else { return null }
  let diff = now_ms - started
  if (if diff < 0 { -diff } else { diff }) > observe_model.MAX_DURATION_MS { return null }
  let duration_value = obj.get("durationMs") ?? null
  var duration = 0.0
  if let Ok(value) = duration_value.require(Int) { duration = value.float() } else if let Ok(value) = duration_value.require(Float) { duration = value } else { return null }
  if duration < 0.0 or duration > 86400000.0 { return null }
  guard let asset = observe_model.text_of(obj.get("asset") ?? null) else { return null }
  if !ASSET.matches(asset) { return null }
  guard let dropped = observe_model.count_of(obj.get("dropped") ?? null, 0) else { return null }
  if dropped > 1000000000000 { return null }
  guard let trace_raw = observe_model.map_of(obj.get("trace") ?? null) else { return null }
  if trace_raw.keys().len() != 2 or !("traceId" in trace_raw) or !("spanId" in trace_raw) { return null }
  guard let trace_id = observe_model.text_of(trace_raw.get("traceId") ?? null) else { return null }
  guard let span_id = observe_model.text_of(trace_raw.get("spanId") ?? null) else { return null }
  if !observe_model.TRACE_ID.matches(trace_id) or !observe_model.SPAN_ID.matches(span_id) { return null }
  guard let work_raw = observe_model.map_of(obj.get("work") ?? null) else { return null }
  var work: Map[Int] = {}
  for key in work_raw.keys() |> sort() {
    if !(key in PHASES) { return null }
    guard let count = observe_model.count_of(work_raw.get(key) ?? null, 0) else { return null }
    if count > 86400000000 { return null }
    work[key] = count
  }
  BrowserJourney(schemaVersion: 1, source:, range:, cache:, outcome:, startedAtMs: started, durationMs: duration, trace: JourneyTrace(traceId: trace_id, spanId: span_id), work:, asset:, dropped:)
}
