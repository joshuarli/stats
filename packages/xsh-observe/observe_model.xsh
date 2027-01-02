##! Shared constants, value types and small pure helpers for the observe package.

## Event ingest schema version.
export const INGEST_SCHEMA_VERSION = 1
## Maximum request body bytes for observe ingest.
export const MAX_BATCH_BYTES = 65536
## Maximum events in one observe batch.
export const MAX_EVENTS = 128
## Maximum work keys on an event.
export const MAX_WORK_MEASUREMENTS = 16
## Maximum batches accepted per service per minute.
export const MAX_BATCHES_PER_WINDOW = 120
## Rate-limit window duration.
export const RATE_LIMIT_WINDOW_MS = 60000
## Maximum event duration in milliseconds.
export const MAX_DURATION_MS = 86400000
## Maximum work counter value.
export const MAX_WORK_VALUE = 1000000000000
## Stored event provenance label.
export const PROVENANCE = "application"
## Maximum series entries in an interval frame.
export const MAX_FRAME_SERIES = 32
## Maximum encoded series bytes in an interval frame.
export const MAX_FRAME_SERIES_BYTES = 49152
## Clock minute length.
export const FRAME_MINUTE_MS = 60000
## Longest empty interval frame.
export const FRAME_IDLE_MS = 300000
## Histogram bucket count.
export const HISTOGRAM_BUCKETS = 104
## Highest histogram bucket index.
export const MAX_HISTOGRAM_BUCKET = 103

## Seven-day retention window.
export const RETENTION_MS = 604800000
## Allowed future clock skew for events and frames.
export const MAX_FUTURE_SKEW_MS = 300000
## Maximum summary buckets in one response.
export const MAX_SUMMARY_BUCKETS = 120
## Maximum stack frames kept per error.
export const MAX_FRAMES_PER_ERROR = 32
## Maximum stack text bytes.
export const MAX_STACK_BYTES = 4096
## Maximum redacted message bytes.
export const MAX_MESSAGE_BYTES = 512
## Maximum error name bytes.
export const MAX_NAME_BYTES = 128
## Maximum label bytes.
export const MAX_LABEL_BYTES = 128
## In-app frames used for grouping.
export const GROUPING_FRAMES = 5
## Maximum issue rows retained.
export const MAX_ISSUES = 1000
## Maximum page size for issue reads.
export const MAX_PAGE_SIZE = 100
## Row batch size for cleanup statements.
export const CLEANUP_BATCH = 1000
## External event row cap per service.
export const EXTERNAL_CAP_ROWS = 50000
## Failed external event row cap share.
export const EXTERNAL_CAP_FAILED_ROWS = 25000
## External event payload byte cap per service.
export const EXTERNAL_CAP_PAYLOAD_BYTES = 100663296
## Recent rows protected from cap eviction.
export const CAP_PROTECTED_MS = 900000
## Evictions per cleanup pass.
export const CAP_EVICTIONS_PER_PASS = 250
## Interval frame row cap per service.
export const INTERVAL_CAP_ROWS = 50000
## Interval frame payload byte cap per service.
export const INTERVAL_CAP_PAYLOAD_BYTES = 100663296
## Maximum retained occurrence rows.
export const MAX_RETAINED_OCCURRENCES = 20000
## Minimum interval between cleanups when idle.
export const CLEANUP_INTERVAL_MS = 3600000

## Incident lookback minutes.
export const LOOKBACK_MINUTES = 1440
## Maximum frame history rows read for an incident.
export const MAX_HISTORY_FRAMES = 15000
## Incident current window minutes.
export const CURRENT_MINUTES = 5
## Widest current window minutes.
export const MAX_CURRENT_MINUTES = 30
## Minimum events to judge an operation.
export const MIN_EVENTS = 20
## Minimum failures to judge an operation.
export const MIN_FAILED = 10
## Minimum bad minutes for an incident.
export const MIN_BAD_MINUTES = 3
## Minimum baseline events.
export const MIN_BASELINE_EVENTS = 100
## Minimum failure share rise.
export const MIN_RISE = 0.1
## Unproven failure share threshold.
export const UNPROVEN_SHARE = 0.5
## Counted minutes needed to end onset search.
export const RECOVERY_MINUTES = 15
## Producer silence threshold including delivery slack.
export const SILENT_AFTER_MS = 420000
## Maximum operations included in incident response.
export const MAX_INCIDENT_OPERATIONS = 20
## Maximum silent producers included.
export const MAX_SILENT_PRODUCERS = 20
## Completeness note for finite services.
export const FINITE_COMPLETENESS = "this service is finite: Stats sees only what was sent, so it cannot say whether every run finished; judge completeness from the run's own receipts"
## Successful outcome label.
export const SUCCESS_OUTCOME = "ok"
## Workload backend filter for every job.
export const ANY_BACKEND = "any"
## Work key marking an unknown duration.
export const DURATION_UNKNOWN = "duration_unknown"
## Maximum workload groups returned.
export const MAX_WORKLOAD_GROUPS = 100
## Maximum outcomes listed per workload measure.
export const MAX_WORKLOAD_OUTCOMES = 16
## Maximum releases listed per workload read.
export const MAX_WORKLOAD_RELEASES = 16
## Maximum browser journey body bytes.
export const MAX_UI_JOURNEY_BYTES = 4096
## Browser journey route path.
export const UI_JOURNEY_PATH = "/api/v1/ui-journeys"
## Response header marking browser journey recording.
export const UI_JOURNEY_HEADER = "Stats-Ui-Observations"
## JavaScript safe integer bound.
export const MAX_SAFE_INTEGER = 9007199254740991
const MAX_INTEGER = 9223372036854775807
## Default application event service.
export const APPLICATION_EVENTS_SERVICE = "stats"

## Service slug pattern.
export const SERVICE_SLUG = rx"^[a-z][a-z0-9-]{0,31}$"
## Event id pattern.
export const EVENT_ID = rx"^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$"
## Operation name pattern.
export const OPERATION = rx"^[a-z][A-Za-z0-9_.-]{0,63}$"
## Outcome label pattern.
export const OUTCOME = rx"^[a-z][a-z0-9_-]{0,31}$"
## Release label pattern.
export const RELEASE = rx"^[A-Za-z0-9][A-Za-z0-9._:+-]{0,63}$"
## Instance label pattern.
export const INSTANCE = rx"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$"
## Host label pattern.
export const HOST = rx"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$"
## Work key pattern.
export const WORK_KEY = rx"^[a-z][a-z0-9_]{0,31}$"
## Nonzero trace id pattern.
export const TRACE_ID = rx"^(?!0{32})[0-9a-f]{32}$"
## Nonzero span id pattern.
export const SPAN_ID = rx"^(?!0{16})[0-9a-f]{16}$"
## Error code pattern.
export const ERROR_CODE = rx"^[a-z][a-z0-9_.-]{0,63}$"
## Producer package name pattern.
export const PRODUCER_PACKAGE_NAME = rx"^[A-Za-z@][A-Za-z0-9@._/-]{0,63}$"
## Producer package version pattern.
export const PRODUCER_PACKAGE_VERSION = rx"^[0-9][A-Za-z0-9._+-]{0,63}$"
## Issue fingerprint pattern.
export const FINGERPRINT = rx"^[0-9a-f]{64}$"
## Page cursor pattern.
export const CURSOR = rx"^[0-9]{1,16}\.[0-9a-f]{1,64}$"
## Workload grouping labels.
export const WORKLOAD_GROUPINGS = ["host", "release", "backend", "operation", "outcome"]
## Workload backend labels.
export const WORKLOAD_BACKENDS = ["native", "container"]
## Occurrence source labels.
export const OCCURRENCE_SOURCES = ["uncaught", "caught", "application"]

## Producer delivery evidence.
export type ProducerDelivery = {id: Str, sequence: Int, accepted: Int, dropped: Int, queued: Int, startedAtMs: Int, atMs: Int, sampledOut: Int?}
## Trace context attached to an event.
export type ExternalTrace = {traceId: Str, spanId: Str, parentSpanId: Str?}
## Error code attached to an event.
export type ExternalError = {code: Str}
## Bounded diagnostics attached to an event.
export type ExternalDiagnostics = {version: Int, name: Str, message: Str, frames: List[Str]}
## One external application event.
export type ExternalEvent = {
  delivery: ProducerDelivery?,
  schemaVersion: Int,
  eventId: Str,
  atMs: Int,
  operation: Str,
  outcome: Str,
  durationMs: Int,
  work: Map[Int],
  release: Str,
  service: Str,
  instance: Str?,
  host: Str?,
  trace: ExternalTrace?,
  error: ExternalError?,
  diagnostics: ExternalDiagnostics?,
}
## Producer package identity.
export type ProducerPackage = {name: Str, version: Str}
## Producer package with last seen time.
export type ProducerPackageRecord = {name: Str, version: Str, lastSeenAtMs: Int}
## Frame producer identity.
export type FrameProducer = {id: Str, startedAtMs: Int}
## Frame lifetime totals.
export type FrameTotals = {recorded: Int, failed: Int, invalid: Int, sampledOut: Int, eventsDropped: Int}
## Counts omitted by a frame due to series overflow.
export type FrameOverflow = {series: Int, count: Int, failed: Int}
## One frame series.
export type FrameSeries = {release: Str, operation: Str, outcome: Str, errorCode: Str?, count: Int, kept: Int, durationMsSum: Int, durationMsMax: Int, buckets: List[List[Int]], work: Map[List[Int]]}
## One producer interval frame.
export type IntervalFrame = {schemaVersion: Int, producer: FrameProducer, sequence: Int, fromMs: Int, toMs: Int, final: Bool, totals: FrameTotals, series: List[FrameSeries], overflow: FrameOverflow}
## One decoded batch.
export type ExternalBatch = {events: List[ExternalEvent], intervals: List[IntervalFrame], hasIntervals: Bool, producer: ProducerPackage?}
## One normalized stack frame.
export type StackFrame = {fn: Str?, file: Str, line: Int, column: Int}
## Series facts kept in a frame digest.
export type FrameDigestSeries = {operation: Str, outcome: Str, count: Int, durationMsSum: Int, durationMsMax: Int}
## Lifetime totals kept in a frame digest.
export type FrameDigestTotals = {recorded: Int, failed: Int}
## Reduced frame facts used by coverage reads.
export type FrameDigest = {producer: FrameProducer, sequence: Int, fromMs: Int, toMs: Int, final: Bool, totals: FrameDigestTotals, series: List[FrameDigestSeries], overflow: FrameOverflow}
## One digest record.
export type FrameDigestRecord = {frame: FrameDigest}
## Event delivery evidence for frame coverage.
export type FrameEventEvidenceItem = {producerId: Str?, sampledOut: Bool}

## A decode refusal with its stable code.
export error DecodeError = Refused(code: Str, message: Str)
## An ingest refusal with its stable code.
export error IngestError = Refused(code: Str)
## A store invariant or validation error.
export error StoreError = Invalid(message: Str)

## Adds a stored count to a running total; integer overflow would otherwise end the process.
export pure add_exact(total: Int, value: Int) -> Result[Int, Error] {
  if value < 0 or value > MAX_INTEGER - total { return Err(StoreError.Invalid("application telemetry exceeds exact numeric bounds")) }
  Ok(total + value)
}

## Returns a string when the JSON value is one.
export pure text_of(value: Any) -> Str? {
  match value.require(Str) {
    Ok(found) => found
    Err(_) => null
  }
}

## Returns a boolean when the JSON value is one.
export pure bool_of(value: Any) -> Bool? {
  match value.require(Bool) {
    Ok(found) => found
    Err(_) => null
  }
}

## Accepts JavaScript safe integer numbers, including integral JSON floats.
export pure safe_int(value: Any) -> Int? {
  if let Ok(found) = value.require(Int) {
    return found when found >= -MAX_SAFE_INTEGER and found <= MAX_SAFE_INTEGER
    return null
  }
  if let Ok(found) = value.require(Float) {
    return null when found < -9007199254740991.0 or found > 9007199254740991.0
    match found.floor() {
      Ok(whole) => return whole when whole.float() == found
      Err(_) => return null
    }
  }
  null
}

## Returns a safe integer value.
export pure int_of(value: Any) -> Int? {
  safe_int(value)
}

## Returns a safe integer count at least minimum.
export pure count_of(value: Any, minimum: Int = 0) -> Int? {
  if let found = safe_int(value) { return found when found >= minimum }
  null
}

## Returns a JSON object map when the value is one.
export pure map_of(value: Any) -> Map[Any]? {
  match value.require(Map[Any]) {
    Ok(found) => found
    Err(_) => null
  }
}

## Returns a JSON array when the value is one.
export pure list_of(value: Any) -> List[Any]? {
  match value.require(List[Any]) {
    Ok(found) => found
    Err(_) => null
  }
}

## Compares two strings by code point.
export pure compare_text(left: Str, right: Str) -> Int {
  return -1 when left < right
  return 1 when left > right
  0
}

## Pads a non-negative number with zeroes to width.
export pure pad_number(value: Int, width: Int) -> Str {
  let text = f"{value}"
  let missing = width - text.count_chars()
  if missing <= 0 { return text }
  ("0".repeat(missing) ?? "") + text
}

## Floors integer division toward negative infinity.
export pure floor_div(value: Int, divisor: Int) -> Int {
  var quotient = value / divisor
  if value % divisor < 0 { quotient -= 1 }
  quotient
}

## Formats epoch milliseconds like JavaScript Date.toISOString for years 0..9999.
export pure iso_ms(ms: Int) -> Str {
  let day_ms = 86400000
  let days = floor_div(ms, day_ms)
  let rem = ms - days * day_ms
  let z = days + 719468
  let era = floor_div(z, 146097)
  let doe = z - era * 146097
  let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let y = yoe + era * 400
  let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp = (5 * doy + 2) / 153
  let d = doy - (153 * mp + 2) / 5 + 1
  let m = if mp < 10 { mp + 3 } else { mp - 9 }
  let year = if m <= 2 { y + 1 } else { y }
  let hour = rem / 3600000
  let minute = (rem % 3600000) / 60000
  let second = (rem % 60000) / 1000
  let millis = rem % 1000
  f"{pad_number(year, 4)}-{pad_number(m, 2)}-{pad_number(d, 2)}T{pad_number(hour, 2)}:{pad_number(minute, 2)}:{pad_number(second, 2)}.{pad_number(millis, 3)}Z"
}

## UTF-8 byte width of one code point.
export pure utf8_width(code_point: Int) -> Int {
  return 1 when code_point < 128
  return 2 when code_point < 2048
  return 3 when code_point < 65536
  4
}

## UTF-8 truncation never splits a character.
export pure truncate_utf8(text: Str, max_bytes: Int) -> Str {
  var bytes = 0
  var end = 0
  for char in text {
    let width = utf8_width(char.ord() ?? 0)
    if bytes + width > max_bytes { break }
    bytes += width
    end += 1
  }
  text[0..end]
}
