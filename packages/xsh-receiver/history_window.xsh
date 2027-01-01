##! Parse host history queries and choose the Node retention resolution.

## Named host history ranges.
export enum Range: Str { Hour = "1h", SixHours = "6h", Day = "24h", Week = "7d", Month = "30d" }
## The resolution selected for a history window.
export enum Resolution: Str { Raw = "raw", Minute = "1m", Hourly = "1h" }
## A validated query after applying the reference clock.
export type Window = {range: Range?, from_ms: Int, to_ms: Int, resolution: Resolution}

const RAW_STEP_MS = 15000
const RAW_RETENTION_MS = 172800000
const RAW_SPAN_MS = 43200000
const MINUTE_RETENTION_MS = 604800000
const MAX_SPAN_MS = 2592000000
const MAX_SAFE = 9007199254740991

pure named(text: Str?) -> Range? {
  guard text != null else { return .Hour }
  match text {
    "1h" => .Hour
    "6h" => .SixHours
    "24h" => .Day
    "7d" => .Week
    "30d" => .Month
    else => null
  }
}

pure span(value: Range) -> Int {
  match value { Hour => 3600000, SixHours => 21600000, Day => 86400000, Week => 604800000, Month => MAX_SPAN_MS }
}

## Parse decoded parameters and select a window; null denotes an invalid query or unsafe clock.
export pure select(range_text: Str?, from_text: Str?, to_text: Str?, now_ms: Int) -> Window? {
  return null when now_ms < -MAX_SAFE or now_ms > MAX_SAFE
  var chosen: Range? = null
  var from_ms = 0
  var to_ms = 0
  if from_text == null and to_text == null {
    chosen = named(range_text)
    guard chosen != null else { return null }
    # Number arithmetic preserves Node's rounding even near its safe-integer boundary.
    guard let tick = (now_ms.float() / RAW_STEP_MS.float()).floor() else { return null }
    let end = tick.float() * RAW_STEP_MS.float()
    guard let to_value = end.floor() else { return null }
    guard let from_value = (end - span(chosen).float()).floor() else { return null }
    from_ms = from_value
    to_ms = to_value
  } else {
    return null when range_text != null or from_text == null or to_text == null
    return null unless rx"\A[0-9]{1,15}\z".matches(from_text) and rx"\A[0-9]{1,15}\z".matches(to_text)
    guard let start = from_text.parse_int() else { return null }
    guard let end = to_text.parse_int() else { return null }
    return null when start >= end or end - start > MAX_SPAN_MS
    from_ms = start
    to_ms = end
  }
  let from_number = from_ms.float()
  let to_number = to_ms.float()
  let now_number = now_ms.float()
  let raw = from_number >= now_number - RAW_RETENTION_MS.float() and to_number - from_number <= RAW_SPAN_MS.float()
  let resolution: Resolution = if raw { .Raw } else if from_number >= now_number - MINUTE_RETENTION_MS.float() { .Minute } else { .Hourly }
  Window(range: chosen, from_ms:, to_ms:, resolution:)
}
