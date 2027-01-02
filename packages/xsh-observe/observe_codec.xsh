##! Event and interval-frame decode validation and canonical encoding.
use observe_grouping
use observe_model

const FRAME_KEYS = ["schemaVersion", "producer", "sequence", "fromMs", "toMs", "final", "totals", "series", "overflow"]
const PRODUCER_KEYS = ["id", "startedAtMs"]
const TOTALS_KEYS = ["recorded", "failed", "invalid", "sampledOut", "eventsDropped"]
const SERIES_KEYS = ["release", "operation", "outcome", "errorCode", "count", "kept", "durationMsSum", "durationMsMax", "buckets", "work"]
const SERIES_REQUIRED_KEYS = ["release", "operation", "outcome", "count", "kept", "durationMsSum", "durationMsMax", "buckets", "work"]
const OVERFLOW_KEYS = ["series", "count", "failed"]
const EVENT_KEYS = ["delivery", "schemaVersion", "eventId", "atMs", "operation", "outcome", "durationMs", "work", "release", "service", "instance", "host", "trace", "error", "diagnostics"]
const REQUIRED_KEYS = ["schemaVersion", "eventId", "atMs", "operation", "outcome", "durationMs", "work", "release", "service"]
const TRACE_KEYS = ["traceId", "spanId", "parentSpanId"]
const TRACE_REQUIRED_KEYS = ["traceId", "spanId"]
const DIAGNOSTIC_KEYS = ["version", "name", "message", "frames"]
const ESCAPE_TOKEN = rx"\\\\|\\u[0-9A-Fa-f]{4}"
const UNICODE_ESCAPE = rx"^\\u([0-9A-Fa-f]{4})$"
const BOM = "\u{feff}"

type KeyedSeries = {key: Str, item: observe_model.FrameSeries}

pure refuse(code: Str, message: Str) -> observe_model.DecodeError {
  observe_model.DecodeError.Refused(code:, message:)
}

pure quote(text: Str) -> Str {
  json.encode(text) ?? "\"\""
}

pure field(obj: Map[Any], key: Str) -> Any {
  obj.get(key) ?? null
}

pure work_of(value: Any) -> Map[Int]? {
  guard let obj = observe_model.map_of(value) else { return null }
  if obj.keys().len() > observe_model.MAX_WORK_MEASUREMENTS { return null }
  var work: Map[Int] = {}
  for key in obj.keys() |> sort() {
    if !observe_model.WORK_KEY.matches(key) { return null }
    guard let count = observe_model.count_of(field(obj, key), 0) else { return null }
    if count > observe_model.MAX_WORK_VALUE { return null }
    work[key] = count
  }
  work
}

pure trace_of(value: Any) -> observe_model.ExternalTrace? {
  guard let obj = observe_model.map_of(value) else { return null }
  for key in obj.keys() {
    if !(key in TRACE_KEYS) { return null }
  }
  for key in TRACE_REQUIRED_KEYS {
    if !(key in obj) { return null }
  }
  guard let trace_id = observe_model.text_of(field(obj, "traceId")) else { return null }
  guard let span_id = observe_model.text_of(field(obj, "spanId")) else { return null }
  if !observe_model.TRACE_ID.matches(trace_id) or !observe_model.SPAN_ID.matches(span_id) { return null }
  var parent: Str? = null
  if "parentSpanId" in obj {
    guard let text = observe_model.text_of(field(obj, "parentSpanId")) else { return null }
    if !observe_model.SPAN_ID.matches(text) or text == span_id { return null }
    parent = text
  }
  observe_model.ExternalTrace(traceId: trace_id, spanId: span_id, parentSpanId: parent)
}

pure error_of(value: Any) -> observe_model.ExternalError? {
  guard let obj = observe_model.map_of(value) else { return null }
  if obj.keys().len() != 1 or !("code" in obj) { return null }
  guard let code = observe_model.text_of(field(obj, "code")) else { return null }
  if !observe_model.ERROR_CODE.matches(code) { return null }
  observe_model.ExternalError(code:)
}

pure hex_value(char: Str) -> Int {
  let value = char.ord() ?? 0
  if value >= 48 and value <= 57 { return value - 48 }
  if value >= 97 and value <= 102 { return value - 87 }
  value - 55
}

pure hex_code(token: Str) -> Int {
  (((hex_value(token[2..3]) * 16 + hex_value(token[3..4])) * 16 + hex_value(token[4..5])) * 16) + hex_value(token[5..6])
}

pure is_high_surrogate(code: Int) -> Bool {
  code >= 55296 and code <= 56319
}

pure is_low_surrogate(code: Int) -> Bool {
  code >= 56320 and code <= 57343
}

## Replaces lone surrogate escapes with U+FFFD while preserving pairs and escaped backslashes.
export pure sanitize_surrogates(text: Str) -> Str {
  if !("\\" in text) { return text }
  let matches = ESCAPE_TOKEN.find(text)
  if matches.is_empty() { return text }
  var parts: List[Str] = []
  var cursor = 0
  var index = 0
  while index < matches.len() {
    let current = matches[index]
    if current.start > cursor { parts += [text.byte_slice(cursor, current.start - cursor)] }
    let token = current.text
    if token.byte_len() == 6 and UNICODE_ESCAPE.matches(token) {
      let code = hex_code(token)
      if is_high_surrogate(code) {
        if index + 1 < matches.len() {
          let following = matches[index + 1]
          if following.start == current.end and following.text.byte_len() == 6 and UNICODE_ESCAPE.matches(following.text) and is_low_surrogate(hex_code(following.text)) {
            parts += [text.byte_slice(current.start, following.end - current.start)]
            cursor = following.end
            index += 2
            continue
          }
        }
        parts += ["\u{fffd}"]
        cursor = current.end
        index += 1
        continue
      }
      if is_low_surrogate(code) {
        parts += ["\u{fffd}"]
        cursor = current.end
        index += 1
        continue
      }
    }
    parts += [token]
    cursor = current.end
    index += 1
  }
  if cursor < text.byte_len() { parts += [text.byte_slice(cursor)] }
  parts.join("")
}

pure strip_bom(text: Str) -> Str {
  return text[1..] when text.starts_with(BOM)
  text
}

## Parses JSON tolerantly for node-written stored payloads and incoming batches.
export pure decode_json_tolerant(text: Str) -> Result[Any, Error] {
  json.decode(sanitize_surrogates(strip_bom(text)))
}

pure slice_text(text: Str, maximum: Int) -> Str {
  if text.count_chars() <= maximum { return text }
  text[0..maximum]
}

pure formatted_frame(frame: observe_model.StackFrame) -> Str {
  let line = if frame.fn == null { f"    at {frame.file}:{frame.line}:{frame.column}" } else { f"    at {frame.fn} ({frame.file}:{frame.line}:{frame.column})" }
  slice_text(line, 512)
}

pure diagnostics_of(value: Any) -> observe_model.ExternalDiagnostics? {
  guard let obj = observe_model.map_of(value) else { return null }
  for key in obj.keys() {
    if !(key in DIAGNOSTIC_KEYS) { return null }
  }
  guard let version = observe_model.int_of(field(obj, "version")) else { return null }
  if version != 1 { return null }
  guard let name_raw = observe_model.text_of(field(obj, "name")) else { return null }
  guard let message_raw = observe_model.text_of(field(obj, "message")) else { return null }
  guard let raw_frames = observe_model.list_of(field(obj, "frames")) else { return null }
  var joined_frames: List[Str] = []
  for item in raw_frames {
    guard let text = observe_model.text_of(item) else { return null }
    if joined_frames.len() < observe_model.MAX_FRAMES_PER_ERROR { joined_frames += [slice_text(text, 512)] }
  }
  let frames = observe_grouping.parse_stack(joined_frames.join("\n"))
  let name = slice_text(name_raw, observe_model.MAX_NAME_BYTES)
  let message = observe_grouping.redacted_message(name, slice_text(message_raw, 512)) ?? ""
  var rendered: List[Str] = []
  for frame in frames { rendered += [formatted_frame(frame)] }
  observe_model.ExternalDiagnostics(version: 1, name:, message:, frames: rendered)
}

pure delivery_of(value: Any) -> observe_model.ProducerDelivery? {
  guard let obj = observe_model.map_of(value) else { return null }
  let keys = obj.keys() |> sort() |> join(",")
  if keys != "accepted,atMs,dropped,id,queued,sequence,startedAtMs" and keys != "accepted,atMs,dropped,id,queued,sampledOut,sequence,startedAtMs" { return null }
  guard let id = observe_model.text_of(field(obj, "id")) else { return null }
  if !observe_model.EVENT_ID.matches(id) { return null }
  guard let sequence = observe_model.count_of(field(obj, "sequence"), 0) else { return null }
  guard let accepted = observe_model.count_of(field(obj, "accepted"), 0) else { return null }
  guard let dropped = observe_model.count_of(field(obj, "dropped"), 0) else { return null }
  guard let queued = observe_model.count_of(field(obj, "queued"), 0) else { return null }
  guard let started_at = observe_model.count_of(field(obj, "startedAtMs"), 0) else { return null }
  guard let at_ms = observe_model.count_of(field(obj, "atMs"), 0) else { return null }
  var sampled_out: Int? = null
  if "sampledOut" in obj {
    guard let sampled = observe_model.count_of(field(obj, "sampledOut"), 0) else { return null }
    sampled_out = sampled
  }
  if !(sequence > 0 and sequence <= accepted and queued <= accepted and started_at > 0 and at_ms >= started_at) { return null }
  observe_model.ProducerDelivery(id:, sequence:, accepted:, dropped:, queued:, startedAtMs: started_at, atMs: at_ms, sampledOut: sampled_out)
}

pure frame_producer_of(value: Any, now_ms: Int) -> Result[observe_model.FrameProducer, observe_model.DecodeError] {
  guard let obj = observe_model.map_of(value) else { return Err(refuse("invalid_producer", "producer must be exactly { id, startedAtMs }")) }
  if obj.keys().len() != PRODUCER_KEYS.len() or !("id" in obj) or !("startedAtMs" in obj) { return Err(refuse("invalid_producer", "producer must be exactly { id, startedAtMs }")) }
  guard let id = observe_model.text_of(field(obj, "id")) else { return Err(refuse("invalid_producer", "producer.id must be 1-64 letters, digits, or ._:- starting with a letter or digit")) }
  if !observe_model.EVENT_ID.matches(id) { return Err(refuse("invalid_producer", "producer.id must be 1-64 letters, digits, or ._:- starting with a letter or digit")) }
  guard let started_at = observe_model.count_of(field(obj, "startedAtMs"), 1) else { return Err(refuse("invalid_producer", "producer.startedAtMs must be a positive integer no more than five minutes in the future")) }
  if started_at > now_ms + observe_model.MAX_FUTURE_SKEW_MS { return Err(refuse("invalid_producer", "producer.startedAtMs must be a positive integer no more than five minutes in the future")) }
  Ok(observe_model.FrameProducer(id:, startedAtMs: started_at))
}

pure producer_package_of(value: Any) -> observe_model.ProducerPackage? {
  guard let obj = observe_model.map_of(value) else { return null }
  if obj.keys().len() != 2 or !("name" in obj) or !("version" in obj) { return null }
  guard let name = observe_model.text_of(field(obj, "name")) else { return null }
  guard let version = observe_model.text_of(field(obj, "version")) else { return null }
  if !observe_model.PRODUCER_PACKAGE_NAME.matches(name) or !observe_model.PRODUCER_PACKAGE_VERSION.matches(version) { return null }
  observe_model.ProducerPackage(name:, version:)
}

pure frame_totals_of(value: Any) -> observe_model.FrameTotals? {
  guard let obj = observe_model.map_of(value) else { return null }
  if obj.keys().len() != TOTALS_KEYS.len() { return null }
  for key in TOTALS_KEYS {
    if !(key in obj) { return null }
  }
  guard let recorded = observe_model.count_of(field(obj, "recorded"), 0) else { return null }
  guard let failed = observe_model.count_of(field(obj, "failed"), 0) else { return null }
  guard let invalid = observe_model.count_of(field(obj, "invalid"), 0) else { return null }
  guard let sampled_out = observe_model.count_of(field(obj, "sampledOut"), 0) else { return null }
  guard let dropped = observe_model.count_of(field(obj, "eventsDropped"), 0) else { return null }
  observe_model.FrameTotals(recorded:, failed:, invalid:, sampledOut: sampled_out, eventsDropped: dropped)
}

pure frame_overflow_of(value: Any) -> observe_model.FrameOverflow? {
  guard let obj = observe_model.map_of(value) else { return null }
  if obj.keys().len() != OVERFLOW_KEYS.len() or !("series" in obj) or !("count" in obj) or !("failed" in obj) { return null }
  guard let series = observe_model.count_of(field(obj, "series"), 0) else { return null }
  guard let count = observe_model.count_of(field(obj, "count"), 0) else { return null }
  guard let failed = observe_model.count_of(field(obj, "failed"), 0) else { return null }
  if series == 0 {
    if count != 0 or failed != 0 { return null }
  } else if count < series or failed > count { return null }
  observe_model.FrameOverflow(series:, count:, failed:)
}

pure frame_series_of(value: Any) -> Result[observe_model.FrameSeries, observe_model.DecodeError] {
  guard let obj = observe_model.map_of(value) else { return Err(refuse("invalid_series", "each series entry must be an object")) }
  for key in obj.keys() {
    if !(key in SERIES_KEYS) { return Err(refuse("invalid_series", f"series has an unexpected field {key}")) }
  }
  for key in SERIES_REQUIRED_KEYS {
    if !(key in obj) { return Err(refuse("invalid_series", f"series is missing {key}")) }
  }
  guard let release = observe_model.text_of(field(obj, "release")) else { return Err(refuse("invalid_series", "series release is invalid")) }
  if !observe_model.RELEASE.matches(release) { return Err(refuse("invalid_series", "series release is invalid")) }
  guard let operation = observe_model.text_of(field(obj, "operation")) else { return Err(refuse("invalid_series", "series operation is invalid")) }
  if !observe_model.OPERATION.matches(operation) { return Err(refuse("invalid_series", "series operation is invalid")) }
  guard let outcome = observe_model.text_of(field(obj, "outcome")) else { return Err(refuse("invalid_series", "series outcome is invalid")) }
  if !observe_model.OUTCOME.matches(outcome) { return Err(refuse("invalid_series", "series outcome is invalid")) }
  var error_code: Str? = null
  if "errorCode" in obj {
    guard let code = observe_model.text_of(field(obj, "errorCode")) else { return Err(refuse("invalid_series", "series errorCode is allowed only for a failing outcome")) }
    if !observe_model.ERROR_CODE.matches(code) or outcome == observe_model.SUCCESS_OUTCOME { return Err(refuse("invalid_series", "series errorCode is allowed only for a failing outcome")) }
    error_code = code
  }
  guard let count = observe_model.count_of(field(obj, "count"), 1) else { return Err(refuse("invalid_series", "series count must be positive and kept must be between 0 and count")) }
  guard let kept = observe_model.count_of(field(obj, "kept"), 0) else { return Err(refuse("invalid_series", "series count must be positive and kept must be between 0 and count")) }
  if kept > count { return Err(refuse("invalid_series", "series count must be positive and kept must be between 0 and count")) }
  guard let duration_sum = observe_model.count_of(field(obj, "durationMsSum"), 0) else { return Err(refuse("invalid_series", "series durations must be non-negative integers with durationMsMax <= durationMsSum and <= 86400000")) }
  guard let duration_max = observe_model.count_of(field(obj, "durationMsMax"), 0) else { return Err(refuse("invalid_series", "series durations must be non-negative integers with durationMsMax <= durationMsSum and <= 86400000")) }
  if duration_max > observe_model.MAX_DURATION_MS or duration_max > duration_sum { return Err(refuse("invalid_series", "series durations must be non-negative integers with durationMsMax <= durationMsSum and <= 86400000")) }
  guard let raw_buckets = observe_model.list_of(field(obj, "buckets")) else { return Err(refuse("invalid_histogram", "series buckets must be an array of [bucket, count] pairs")) }
  var seen_buckets: List[Int] = []
  var bucket_total = 0
  var canonical_buckets: List[List[Int]] = []
  for entry in raw_buckets {
    guard let pair = observe_model.list_of(entry) else { return Err(refuse("invalid_histogram", "each histogram bucket must be [bucket, count]")) }
    if pair.len() != 2 { return Err(refuse("invalid_histogram", "each histogram bucket must be [bucket, count]")) }
    guard let bucket = observe_model.count_of(pair[0], 0) else { return Err(refuse("invalid_histogram", "bucket index must be 0-103, counts positive and indices unique")) }
    guard let bucket_count = observe_model.count_of(pair[1], 1) else { return Err(refuse("invalid_histogram", "bucket index must be 0-103, counts positive and indices unique")) }
    if bucket > observe_model.MAX_HISTOGRAM_BUCKET or bucket in seen_buckets { return Err(refuse("invalid_histogram", "bucket index must be 0-103, counts positive and indices unique")) }
    seen_buckets += [bucket]
    if bucket_total > observe_model.MAX_SAFE_INTEGER - bucket_count { return Err(refuse("invalid_histogram", "histogram counts overflow")) }
    bucket_total += bucket_count
    canonical_buckets += [[bucket, bucket_count]]
  }
  if bucket_total != count { return Err(refuse("invalid_histogram", f"histogram buckets sum to {bucket_total}, not {count}")) }
  canonical_buckets = canonical_buckets |> sort-by { |pair| pair[0] }
  guard let raw_work = observe_model.map_of(field(obj, "work")) else { return Err(refuse("invalid_series", "series work must map work keys to [present, total] non-negative integers with present <= count")) }
  if raw_work.keys().len() > observe_model.MAX_WORK_MEASUREMENTS { return Err(refuse("invalid_series", "series work must be at most 16 keys")) }
  var canonical_work: Map[List[Int]] = {}
  for key in raw_work.keys() |> sort() {
    if !observe_model.WORK_KEY.matches(key) { return Err(refuse("invalid_series", "series work must map work keys to [present, total] non-negative integers with present <= count")) }
    guard let pair = observe_model.list_of(field(raw_work, key)) else { return Err(refuse("invalid_series", "series work must map work keys to [present, total] non-negative integers with present <= count")) }
    if pair.len() != 2 { return Err(refuse("invalid_series", "series work must map work keys to [present, total] non-negative integers with present <= count")) }
    guard let present = observe_model.count_of(pair[0], 0) else { return Err(refuse("invalid_series", "series work must map work keys to [present, total] non-negative integers with present <= count")) }
    guard let total = observe_model.count_of(pair[1], 0) else { return Err(refuse("invalid_series", "series work must map work keys to [present, total] non-negative integers with present <= count")) }
    if present > count { return Err(refuse("invalid_series", "series work must map work keys to [present, total] non-negative integers with present <= count")) }
    canonical_work[key] = [present, total]
  }
  Ok(observe_model.FrameSeries(release:, operation:, outcome:, errorCode: error_code, count:, kept:, durationMsSum: duration_sum, durationMsMax: duration_max, buckets: canonical_buckets, work: canonical_work))
}

pure series_key(series: observe_model.FrameSeries) -> Str {
  let nul = bytes.from_ints([0]).utf8() ?? ""
  series.release + nul + series.operation + nul + series.outcome + nul + (series.errorCode ?? "")
}

pure sort_series(series: List[observe_model.FrameSeries]) -> List[observe_model.FrameSeries] {
  var keyed: List[KeyedSeries] = []
  for item in series { keyed += [KeyedSeries(key: series_key(item), item:)] }
  var ordered: List[observe_model.FrameSeries] = []
  for entry in keyed |> sort-by .key { ordered += [entry.item] }
  ordered
}

pure interval_frame_of(value: Any, now_ms: Int) -> Result[observe_model.IntervalFrame, observe_model.DecodeError] {
  guard let obj = observe_model.map_of(value) else { return Err(refuse("invalid_interval", "each interval frame must be an object")) }
  for key in obj.keys() {
    if !(key in FRAME_KEYS) { return Err(refuse("invalid_interval", f"interval frame has an unexpected field {key}")) }
  }
  if "schemaVersion" in obj {
    let version = observe_model.int_of(field(obj, "schemaVersion")) ?? -1
    if version != observe_model.INGEST_SCHEMA_VERSION { return Err(refuse("invalid_schema_version", "schemaVersion must be 1")) }
  }
  for key in FRAME_KEYS {
    if !(key in obj) { return Err(refuse("invalid_interval", f"interval frame is missing {key}")) }
  }
  let producer = frame_producer_of(field(obj, "producer"), now_ms)?
  guard let sequence = observe_model.count_of(field(obj, "sequence"), 1) else { return Err(refuse("invalid_sequence", "sequence must be a positive integer")) }
  guard let from_ms = observe_model.count_of(field(obj, "fromMs"), 1) else { return Err(refuse("invalid_time", "frame times must be positive integers")) }
  guard let to_ms = observe_model.count_of(field(obj, "toMs"), 1) else { return Err(refuse("invalid_time", "frame times must be positive integers")) }
  if to_ms <= from_ms or producer.startedAtMs > from_ms { return Err(refuse("invalid_time", "frame must end after it starts and start within its producer lifetime")) }
  if to_ms <= now_ms - observe_model.RETENTION_MS { return Err(refuse("expired_event", f"frame is older than the {observe_model.RETENTION_MS} ms retention")) }
  if to_ms > now_ms + observe_model.MAX_FUTURE_SKEW_MS { return Err(refuse("future_event", f"frame is more than {observe_model.MAX_FUTURE_SKEW_MS} ms in the future")) }
  guard let final = observe_model.bool_of(field(obj, "final")) else { return Err(refuse("invalid_interval", "final must be a boolean")) }
  guard let totals = frame_totals_of(field(obj, "totals")) else { return Err(refuse("invalid_totals", "totals must hold non-negative integer recorded, failed, invalid, sampledOut and eventsDropped")) }
  guard let overflow = frame_overflow_of(field(obj, "overflow")) else { return Err(refuse("invalid_overflow", "overflow must hold non-negative integer series, count and failed with failed <= count")) }
  guard let raw_series = observe_model.list_of(field(obj, "series")) else { return Err(refuse("invalid_series", "series must be an array of at most 32 entries")) }
  if raw_series.len() > observe_model.MAX_FRAME_SERIES { return Err(refuse("invalid_series", "series must be an array of at most 32 entries")) }
  var parsed_series: List[observe_model.FrameSeries] = []
  var keys: List[Str] = []
  var frame_count = 0
  var frame_failed = 0
  var safe_counts = true
  for item in raw_series {
    let parsed = frame_series_of(item)?
    let key = series_key(parsed)
    if key in keys { return Err(refuse("invalid_series", "series keys must be unique within a frame")) }
    keys += [key]
    parsed_series += [parsed]
    if frame_count > observe_model.MAX_SAFE_INTEGER - parsed.count { safe_counts = false } else { frame_count += parsed.count }
    if parsed.outcome != observe_model.SUCCESS_OUTCOME {
      if frame_failed > observe_model.MAX_SAFE_INTEGER - parsed.count { safe_counts = false } else { frame_failed += parsed.count }
    }
  }
  parsed_series = sort_series(parsed_series)
  let joined = "[" + encode_plain_series_list(parsed_series) + "]"
  if joined.byte_len() > observe_model.MAX_FRAME_SERIES_BYTES { return Err(refuse("interval_too_large", f"encoded series exceeds {observe_model.MAX_FRAME_SERIES_BYTES} bytes")) }
  if safe_counts {
    if frame_count > observe_model.MAX_SAFE_INTEGER - overflow.count or frame_failed > observe_model.MAX_SAFE_INTEGER - overflow.failed {
      safe_counts = false
    } else {
      frame_count += overflow.count
      frame_failed += overflow.failed
    }
  }
  if !safe_counts or frame_count > totals.recorded or frame_failed > totals.failed { return Err(refuse("invalid_totals", "frame counts exceed lifetime totals")) }
  let holds_counts = !parsed_series.is_empty() or overflow.series > 0 or overflow.count > 0 or overflow.failed > 0
  if holds_counts {
    if observe_model.floor_div(from_ms, observe_model.FRAME_MINUTE_MS) != observe_model.floor_div(to_ms - 1, observe_model.FRAME_MINUTE_MS) {
      return Err(refuse("invalid_interval", "a frame holding counts must lie within one clock minute"))
    }
  } else if to_ms - from_ms > observe_model.FRAME_IDLE_MS {
    return Err(refuse("invalid_interval", f"an empty frame must last at most {observe_model.FRAME_IDLE_MS} ms"))
  }
  Ok(observe_model.IntervalFrame(schemaVersion: observe_model.INGEST_SCHEMA_VERSION, producer:, sequence:, fromMs: from_ms, toMs: to_ms, final:, totals:, series: parsed_series, overflow:))
}

pure event_of(value: Any, service: Str, now_ms: Int, seen: Map[Int]) -> Result[observe_model.ExternalEvent, observe_model.DecodeError] {
  guard let obj = observe_model.map_of(value) else { return Err(refuse("invalid_event", "each event must be an object")) }
  for key in obj.keys() {
    if !(key in EVENT_KEYS) { return Err(refuse("invalid_event", f"event has an unexpected field {key}")) }
  }
  for key in REQUIRED_KEYS {
    if !(key in obj) { return Err(refuse("invalid_event", f"event is missing {key}")) }
  }
  let schema = observe_model.int_of(field(obj, "schemaVersion")) ?? -1
  if schema != observe_model.INGEST_SCHEMA_VERSION { return Err(refuse("invalid_schema_version", "schemaVersion must be 1")) }
  guard let event_id = observe_model.text_of(field(obj, "eventId")) else { return Err(refuse("invalid_event_id", "eventId must be 1-64 letters, digits, or ._:- starting with a letter or digit")) }
  if !observe_model.EVENT_ID.matches(event_id) { return Err(refuse("invalid_event_id", "eventId must be 1-64 letters, digits, or ._:- starting with a letter or digit")) }
  if event_id in seen { return Err(refuse("duplicate_event_id", f"eventId {event_id} appears more than once")) }
  guard let event_service = observe_model.text_of(field(obj, "service")) else { return Err(refuse("invalid_service", f"service must be {service}")) }
  if !observe_model.SERVICE_SLUG.matches(event_service) or event_service != service { return Err(refuse("invalid_service", f"service must be {service}")) }
  guard let at_ms = observe_model.count_of(field(obj, "atMs"), 1) else { return Err(refuse("invalid_time", "atMs must be a positive integer")) }
  if at_ms <= now_ms - observe_model.RETENTION_MS { return Err(refuse("expired_event", f"atMs is older than the {observe_model.RETENTION_MS} ms retention")) }
  if at_ms > now_ms + observe_model.MAX_FUTURE_SKEW_MS { return Err(refuse("future_event", f"atMs is more than {observe_model.MAX_FUTURE_SKEW_MS} ms in the future")) }
  guard let operation = observe_model.text_of(field(obj, "operation")) else { return Err(refuse("invalid_operation", "operation must be 1-64 letters, digits, or ._- starting with a lowercase letter")) }
  if !observe_model.OPERATION.matches(operation) { return Err(refuse("invalid_operation", "operation must be 1-64 letters, digits, or ._- starting with a lowercase letter")) }
  guard let outcome = observe_model.text_of(field(obj, "outcome")) else { return Err(refuse("invalid_outcome", "outcome must be 1-32 lowercase letters, digits, or _- starting with a letter")) }
  if !observe_model.OUTCOME.matches(outcome) { return Err(refuse("invalid_outcome", "outcome must be 1-32 lowercase letters, digits, or _- starting with a letter")) }
  guard let duration = observe_model.count_of(field(obj, "durationMs"), 0) else { return Err(refuse("invalid_duration", f"durationMs must be an integer from 0 to {observe_model.MAX_DURATION_MS}")) }
  if duration > observe_model.MAX_DURATION_MS { return Err(refuse("invalid_duration", f"durationMs must be an integer from 0 to {observe_model.MAX_DURATION_MS}")) }
  guard let work = work_of(field(obj, "work")) else { return Err(refuse("invalid_work", "work must be at most 16 lowercase keys with non-negative integer counts")) }
  guard let release = observe_model.text_of(field(obj, "release")) else { return Err(refuse("invalid_release", "release must be 1-64 letters, digits, or ._:+- starting with a letter or digit")) }
  if !observe_model.RELEASE.matches(release) { return Err(refuse("invalid_release", "release must be 1-64 letters, digits, or ._:+- starting with a letter or digit")) }
  var instance: Str? = null
  if "instance" in obj {
    guard let text = observe_model.text_of(field(obj, "instance")) else { return Err(refuse("invalid_instance", "instance must be 1-128 letters, digits, or ._:- starting with a letter or digit")) }
    if !observe_model.INSTANCE.matches(text) { return Err(refuse("invalid_instance", "instance must be 1-128 letters, digits, or ._:- starting with a letter or digit")) }
    instance = text
  }
  var host: Str? = null
  if "host" in obj {
    guard let text = observe_model.text_of(field(obj, "host")) else { return Err(refuse("invalid_host", "host must be 1-128 letters, digits, or ._:- starting with a letter or digit")) }
    if !observe_model.HOST.matches(text) { return Err(refuse("invalid_host", "host must be 1-128 letters, digits, or ._:- starting with a letter or digit")) }
    host = text
  }
  var trace: observe_model.ExternalTrace? = null
  if "trace" in obj {
    trace = trace_of(field(obj, "trace"))
    if trace == null { return Err(refuse("invalid_trace", "trace must hold a nonzero 32-hex traceId, 16-hex spanId and optional distinct 16-hex parentSpanId")) }
  }
  var raised_error: observe_model.ExternalError? = null
  if "error" in obj {
    raised_error = error_of(field(obj, "error"))
    if raised_error == null { return Err(refuse("invalid_error", "error must be exactly { code } with 1-64 lowercase letters, digits, or _.- starting with a letter")) }
    if outcome == observe_model.SUCCESS_OUTCOME { return Err(refuse("invalid_error", f"error is allowed only when outcome is not {observe_model.SUCCESS_OUTCOME}")) }
  }
  var diagnostics: observe_model.ExternalDiagnostics? = null
  if "diagnostics" in obj {
    diagnostics = diagnostics_of(field(obj, "diagnostics"))
    if diagnostics == null { return Err(refuse("invalid_event", "invalid diagnostics")) }
  }
  var delivery: observe_model.ProducerDelivery? = null
  if "delivery" in obj {
    delivery = delivery_of(field(obj, "delivery"))
    if delivery == null { return Err(refuse("invalid_event", "invalid producer delivery evidence")) }
    let delivered = delivery?.atMs ?? 0
    if delivered > now_ms + observe_model.MAX_FUTURE_SKEW_MS { return Err(refuse("invalid_event", "invalid producer delivery evidence")) }
  }
  Ok(observe_model.ExternalEvent(delivery:, schemaVersion: observe_model.INGEST_SCHEMA_VERSION, eventId: event_id, atMs: at_ms, operation:, outcome:, durationMs: duration, work:, release:, service: event_service, instance:, host:, trace:, error: raised_error, diagnostics:))
}

## Decodes a batch value with the contract's validation order and canonical series ordering.
export pure decode_batch_value(value: Any, service: Str, now_ms: Int) -> Result[observe_model.ExternalBatch, observe_model.DecodeError] {
  guard let obj = observe_model.map_of(value) else { return Err(refuse("invalid_batch", "body must be an object with events")) }
  for key in obj.keys() {
    if key != "events" and key != "intervals" and key != "producer" { return Err(refuse("invalid_batch", "body must be an object with only events, intervals and producer")) }
  }
  if !("events" in obj) { return Err(refuse("invalid_batch", "body is missing events")) }
  guard let raw = observe_model.list_of(field(obj, "events")) else { return Err(refuse("invalid_batch", "events must be an array")) }
  if raw.len() > observe_model.MAX_EVENTS { return Err(refuse("too_many_events", f"events must hold at most {observe_model.MAX_EVENTS} entries")) }
  var has_intervals = false
  var raw_intervals: List[Any] = []
  if "intervals" in obj {
    guard let intervals = observe_model.list_of(field(obj, "intervals")) else { return Err(refuse("invalid_intervals", "intervals must be a non-empty array when present")) }
    if intervals.is_empty() { return Err(refuse("invalid_intervals", "intervals must be a non-empty array when present")) }
    raw_intervals = intervals
    has_intervals = true
  }
  if raw.is_empty() and !has_intervals { return Err(refuse("invalid_batch", "events must be a non-empty array when intervals is absent")) }
  var producer: observe_model.ProducerPackage? = null
  if "producer" in obj {
    producer = producer_package_of(field(obj, "producer"))
    if producer == null { return Err(refuse("invalid_producer", "producer must be exactly { name, version } with a package name and a version starting with a digit")) }
  }
  var seen: Map[Int] = {}
  var events: List[observe_model.ExternalEvent] = []
  for item in raw {
    let event = event_of(item, service, now_ms, seen)?
    seen[event.eventId] = 1
    events += [event]
  }
  var intervals: List[observe_model.IntervalFrame] = []
  for item in raw_intervals {
    intervals += [interval_frame_of(item, now_ms)?]
  }
  Ok(observe_model.ExternalBatch(events:, intervals:, hasIntervals: has_intervals, producer:))
}

## Decodes one JSON batch body.
export pure decode_batch(text: Str, service: Str, now_ms: Int) -> Result[observe_model.ExternalBatch, observe_model.DecodeError] {
  match decode_json_tolerant(text) {
    Ok(value) => decode_batch_value(value, service, now_ms)
    Err(_) => Err(refuse("invalid_json", "body is not valid JSON"))
  }
}

pure encode_work(work: Map[Int]) -> Str {
  var parts: List[Str] = []
  for key in work.keys() |> sort() {
    parts += [f"{quote(key)}:{work.get(key) ?? 0}"]
  }
  f"{{{parts.join(",")}}}"
}

pure encode_delivery(delivery: observe_model.ProducerDelivery) -> Str {
  var fields = f"\"id\":{quote(delivery.id)},\"sequence\":{delivery.sequence},\"accepted\":{delivery.accepted},\"dropped\":{delivery.dropped},\"queued\":{delivery.queued},\"startedAtMs\":{delivery.startedAtMs},\"atMs\":{delivery.atMs}"
  if let sampled = delivery.sampledOut { fields += f",\"sampledOut\":{sampled}" }
  f"{{{fields}}}"
}

pure encode_diagnostics(diagnostics: observe_model.ExternalDiagnostics) -> Str {
  var frames: List[Str] = []
  for frame in diagnostics.frames { frames += [quote(frame)] }
  f"\"version\":{diagnostics.version},\"name\":{quote(diagnostics.name)},\"message\":{quote(diagnostics.message)},\"frames\":[{frames.join(",")}]"
}

## Canonical event JSON, matching the TypeScript field order.
export pure encode_event(event: observe_model.ExternalEvent) -> Str {
  var parts: List[Str] = []
  if let delivery = event.delivery { parts += [f"\"delivery\":{encode_delivery(delivery)}"] }
  parts += [
    f"\"schemaVersion\":{event.schemaVersion}",
    f"\"eventId\":{quote(event.eventId)}",
    f"\"atMs\":{event.atMs}",
    f"\"operation\":{quote(event.operation)}",
    f"\"outcome\":{quote(event.outcome)}",
    f"\"durationMs\":{event.durationMs}",
    f"\"work\":{encode_work(event.work)}",
    f"\"release\":{quote(event.release)}",
    f"\"service\":{quote(event.service)}",
  ]
  if let value = event.instance { parts += [f"\"instance\":{quote(value)}"] }
  if let value = event.host { parts += [f"\"host\":{quote(value)}"] }
  if let value = event.trace {
    var trace = f"\"traceId\":{quote(value.traceId)},\"spanId\":{quote(value.spanId)}"
    if let parent = value.parentSpanId { trace += f",\"parentSpanId\":{quote(parent)}" }
    parts += [f"\"trace\":{{{trace}}}"]
  }
  if let value = event.error { parts += [f"\"error\":{{\"code\":{quote(value.code)}}}"] }
  if let value = event.diagnostics { parts += [f"\"diagnostics\":{{{encode_diagnostics(value)}}}"] }
  f"{{{parts.join(",")}}}"
}

pure encode_buckets(buckets: List[List[Int]]) -> Str {
  var parts: List[Str] = []
  for pair in buckets { parts += [f"[{pair[0]},{pair[1]}]"] }
  f"[{parts.join(",")}]"
}

pure encode_series_work(work: Map[List[Int]]) -> Str {
  var parts: List[Str] = []
  for key in work.keys() |> sort() {
    let pair = work.get(key) ?? [0, 0]
    parts += [f"{quote(key)}:[{pair[0]},{pair[1]}]"]
  }
  f"{{{parts.join(",")}}}"
}

pure encode_plain_series(series: observe_model.FrameSeries) -> Str {
  var parts: List[Str] = [
    f"\"release\":{quote(series.release)}",
    f"\"operation\":{quote(series.operation)}",
    f"\"outcome\":{quote(series.outcome)}",
  ]
  if let code = series.errorCode { parts += [f"\"errorCode\":{quote(code)}"] }
  parts += [
    f"\"count\":{series.count}",
    f"\"kept\":{series.kept}",
    f"\"durationMsSum\":{series.durationMsSum}",
    f"\"durationMsMax\":{series.durationMsMax}",
    f"\"buckets\":{encode_buckets(series.buckets)}",
    f"\"work\":{encode_series_work(series.work)}",
  ]
  f"{{{parts.join(",")}}}"
}

pure encode_plain_series_list(series: List[observe_model.FrameSeries]) -> Str {
  var parts: List[Str] = []
  for item in series { parts += [encode_plain_series(item)] }
  parts.join(",")
}

## Canonical interval frame JSON, matching the TypeScript field order.
export pure encode_interval_frame(frame: observe_model.IntervalFrame) -> Str {
  let producer = f"{{\"id\":{quote(frame.producer.id)},\"startedAtMs\":{frame.producer.startedAtMs}}}"
  let totals = f"{{\"recorded\":{frame.totals.recorded},\"failed\":{frame.totals.failed},\"invalid\":{frame.totals.invalid},\"sampledOut\":{frame.totals.sampledOut},\"eventsDropped\":{frame.totals.eventsDropped}}}"
  let overflow = f"{{\"series\":{frame.overflow.series},\"count\":{frame.overflow.count},\"failed\":{frame.overflow.failed}}}"
  let final = if frame.final { "true" } else { "false" }
  f"{{\"schemaVersion\":{frame.schemaVersion},\"producer\":{producer},\"sequence\":{frame.sequence},\"fromMs\":{frame.fromMs},\"toMs\":{frame.toMs},\"final\":{final},\"totals\":{totals},\"series\":[{encode_plain_series_list(frame.series)}],\"overflow\":{overflow}}}"
}

## Canonical batch JSON, matching the test support encoder field order.
export pure encode_batch(batch: observe_model.ExternalBatch) -> Str {
  var events: List[Str] = []
  for event in batch.events { events += [encode_event(event)] }
  var tail = ""
  if let producer = batch.producer {
    tail += f",\"producer\":{{\"name\":{quote(producer.name)},\"version\":{quote(producer.version)}}}"
  }
  if !batch.intervals.is_empty() {
    var frames: List[Str] = []
    for frame in batch.intervals { frames += [encode_interval_frame(frame)] }
    tail += f",\"intervals\":[{frames.join(",")}]"
  }
  f"{{\"events\":[{events.join(",")}]{tail}}}"
}

pure stored_diagnostics_of(value: Any) -> observe_model.ExternalDiagnostics? {
  guard let obj = observe_model.map_of(value) else { return null }
  guard let version = observe_model.int_of(field(obj, "version")) else { return null }
  guard let name = observe_model.text_of(field(obj, "name")) else { return null }
  guard let message = observe_model.text_of(field(obj, "message")) else { return null }
  guard let raw_frames = observe_model.list_of(field(obj, "frames")) else { return null }
  var frames: List[Str] = []
  for item in raw_frames {
    guard let text = observe_model.text_of(item) else { return null }
    frames += [text]
  }
  observe_model.ExternalDiagnostics(version:, name:, message:, frames:)
}

## Parses a stored canonical event payload without re-normalizing its fields or applying time or service checks.
export pure parse_stored_event(payload: Str) -> Result[observe_model.ExternalEvent, Error] {
  guard let obj = observe_model.map_of(decode_json_tolerant(payload)?) else { return Err(observe_model.StoreError.Invalid("stored event payload is malformed")) }
  guard let schema = observe_model.int_of(field(obj, "schemaVersion")) else { return Err(observe_model.StoreError.Invalid("stored event payload is malformed")) }
  guard let event_id = observe_model.text_of(field(obj, "eventId")) else { return Err(observe_model.StoreError.Invalid("stored event payload is malformed")) }
  guard let at_ms = observe_model.int_of(field(obj, "atMs")) else { return Err(observe_model.StoreError.Invalid("stored event payload is malformed")) }
  guard let operation = observe_model.text_of(field(obj, "operation")) else { return Err(observe_model.StoreError.Invalid("stored event payload is malformed")) }
  guard let outcome = observe_model.text_of(field(obj, "outcome")) else { return Err(observe_model.StoreError.Invalid("stored event payload is malformed")) }
  guard let duration = observe_model.int_of(field(obj, "durationMs")) else { return Err(observe_model.StoreError.Invalid("stored event payload is malformed")) }
  guard let work = work_of(field(obj, "work")) else { return Err(observe_model.StoreError.Invalid("stored event payload is malformed")) }
  guard let release = observe_model.text_of(field(obj, "release")) else { return Err(observe_model.StoreError.Invalid("stored event payload is malformed")) }
  guard let event_service = observe_model.text_of(field(obj, "service")) else { return Err(observe_model.StoreError.Invalid("stored event payload is malformed")) }
  var instance: Str? = null
  if "instance" in obj { instance = observe_model.text_of(field(obj, "instance")) }
  var host: Str? = null
  if "host" in obj { host = observe_model.text_of(field(obj, "host")) }
  var trace: observe_model.ExternalTrace? = null
  if "trace" in obj { trace = trace_of(field(obj, "trace")) }
  var raised_error: observe_model.ExternalError? = null
  if "error" in obj { raised_error = error_of(field(obj, "error")) }
  var diagnostics: observe_model.ExternalDiagnostics? = null
  if "diagnostics" in obj { diagnostics = stored_diagnostics_of(field(obj, "diagnostics")) }
  var delivery: observe_model.ProducerDelivery? = null
  if "delivery" in obj { delivery = delivery_of(field(obj, "delivery")) }
  Ok(observe_model.ExternalEvent(delivery:, schemaVersion: schema, eventId: event_id, atMs: at_ms, operation:, outcome:, durationMs: duration, work:, release:, service: event_service, instance:, host:, trace:, error: raised_error, diagnostics:))
}

## Parses a stored interval frame payload without applying retention checks.
export pure parse_stored_frame(payload: Str) -> Result[observe_model.IntervalFrame, Error] {
  let raw = decode_json_tolerant(payload)?
  guard let obj = observe_model.map_of(raw) else { return Err(observe_model.StoreError.Invalid("stored frame payload is malformed")) }
  guard let to_ms = observe_model.count_of(field(obj, "toMs"), 1) else { return Err(observe_model.StoreError.Invalid("stored frame payload is malformed")) }
  match interval_frame_of(raw, to_ms) {
    Ok(frame) => Ok(frame)
    Err(_) => Err(observe_model.StoreError.Invalid("stored frame payload is malformed"))
  }
}
