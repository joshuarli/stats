##! Units, percentages, UTC timestamps and health thresholds shared by the pages.
use html

## Placeholder shown when a value is absent.
export const ONE = "—"
## Abbreviated UTC month names.
export const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
## Time ranges accepted by the dashboard.
export const RANGES = ["1h", "6h", "24h", "7d", "30d"]
const BYTE_UNITS = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
## Human labels for the time ranges.
export const RANGE_LABELS: Map[Str] = {"1h": "Past 1 hour", "6h": "Past 6 hours", "24h": "Past 24 hours", "7d": "Past 7 days", "30d": "Past 30 days"}
## Duration of each time range in milliseconds.
export const RANGE_MS: Map[Int] = {"1h": 3600000, "6h": 21600000, "24h": 86400000, "7d": 604800000, "30d": 2592000000}

## Elevated and critical thresholds with comparison direction.
export type Limits = {elevated: Float, critical: Float, direction: Str}
## Health classification returned by limit checks.
export type Health = Str
## UTC calendar fields for an epoch millisecond timestamp.
export type Calendar = {year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int}
## Host fields that decide its status label.
export type HostStatusInput = {revoked: Bool, online: Bool, freshness: Str?, retiredAtMs: Int?}

## CPU percent limits.
export const LIMITS_CPU = {elevated: 70.0, critical: 90.0, direction: "above"}
## Memory used percent limits.
export const LIMITS_MEMORY = {elevated: 85.0, critical: 95.0, direction: "above"}
## PSI some average limits.
export const LIMITS_PRESSURE = {elevated: 10.0, critical: 25.0, direction: "above"}
## Memory pressure warn share limits.
export const LIMITS_MEMORY_PRESSURE = {elevated: 5.0, critical: 25.0, direction: "above"}
## Disk busy percent limits.
export const LIMITS_DISK_BUSY = {elevated: 70.0, critical: 95.0, direction: "above"}
## Filesystem used percent limits.
export const LIMITS_FILESYSTEM = {elevated: 80.0, critical: 90.0, direction: "above"}
## Swap paging byte rate limits.
export const LIMITS_SWAP = {elevated: 1048576.0, critical: 16777216.0, direction: "above"}
## Network faults per second limits.
export const LIMITS_NET_FAULTS = {elevated: 1.0, critical: 10.0, direction: "above"}
## Block p99 latency limits in microseconds.
export const LIMITS_BLOCK_P99 = {elevated: 25000.0, critical: 100000.0, direction: "above"}

## Pad text on the left to a character width.
export pure pad_left(text: Str, width: Int, fill: Str) -> Str {
  let missing = width - text.count_chars()
  if missing <= 0 { return text }
  (fill.repeat(missing)?) + text
}

## Format an integer as two decimal digits.
export pure pad2(value: Int) -> Str {
  if value >= 0 and value < 10 { return "0" + f"{value}" }
  f"{value}"
}

## Insert thousands separators into a decimal integer string.
export pure group_integer(text: Str) -> Str {
  let length = text.count_chars()
  if length <= 3 { return text }
  var parts: List[Str] = []
  let first = length % 3
  var index = 0
  if first > 0 {
    parts += [text[..first]]
    index = first
  }
  while index < length {
    parts += [text[index..index + 3]]
    index = index + 3
  }
  parts.join(",")
}

## Round to a fixed number of decimals and trim trailing fractional zeroes.
export pure fixed_round(value: Float, digits: Int) -> Str {
  let negative = value < 0.0
  let magnitude = value.abs()
  if digits <= 0 {
    let scaled = (magnitude + 0.5).floor() ?? 0
    let out = if scaled < 1000 { f"{scaled}" } else { group_integer(f"{scaled}") }
    if negative and scaled != 0 { return "-" + out }
    return out
  }
  if digits == 1 {
    let scaled = (magnitude * 10.0 + 0.5).floor() ?? 0
    let whole = scaled / 10
    let frac = scaled % 10
    var out = if whole < 1000 { f"{whole}" } else { group_integer(f"{whole}") }
    if frac != 0 { out = out + "." + f"{frac}" }
    if negative and scaled != 0 { return "-" + out }
    return out
  }
  var scale = 1
  for _ in range(digits) { scale = scale * 10 }
  let scaled = (magnitude * scale.float() + 0.5).floor() ?? 0
  let whole = scaled / scale
  let frac = scaled % scale
  var out = group_integer(f"{whole}")
  if digits > 0 {
    let fraction = pad_left(f"{frac}", digits, "0")
    var end = fraction.byte_len()
    while end > 0 and fraction[end - 1..end] == "0" { end = end - 1 }
    if end > 0 { out = out + "." + fraction[..end] }
  }
  if negative and scaled != 0 { return "-" + out }
  return out
}

## Format a number with at most the given fraction digits, or the missing placeholder.
export pure number_text(value: Float?, digits: Int = 1) -> Str {
  guard let found = value else { return ONE }
  fixed_round(found, digits)
}

## Format a percentage with at most one fraction digit.
export pure percent(value: Float?) -> Str {
  if let found = value { return fixed_round(found, 1) + "%" }
  ONE
}

## Share of total that is used, clamped to 0..100, or null when unavailable.
export pure percent_used(total: Float?, available: Float?) -> Float? {
  guard let whole = total else { return null }
  guard let free = available else { return null }
  if whole <= 0.0 { return null }
  let share = (whole - free) / whole * 100.0
  if share < 0.0 { 0.0 } else if share > 100.0 { 100.0 } else { share }
}

## Format bytes with binary units.
export pure bytes_text(value: Float?) -> Str {
  guard let found = value else { return ONE }
  var scaled = found
  var unit = 0
  while scaled.abs() >= 1024.0 and unit < BYTE_UNITS.len() - 1 {
    scaled = scaled / 1024.0
    unit = unit + 1
  }
  f"{fixed_round(scaled, 1)} {BYTE_UNITS[unit]}"
}

## Format a byte rate per second.
export pure rate(value: Float?) -> Str {
  if value == null { return ONE }
  bytes_text(value) + "/s"
}

## Format a count with at most one fraction digit.
export pure count(value: Float?) -> Str {
  guard let found = value else { return ONE }
  fixed_round(found, 1)
}

## Format a per-second count.
export pure per_second(value: Float?) -> Str {
  if value == null { return ONE }
  count(value) + "/s"
}

## Format watts.
export pure watts(value: Float?) -> Str {
  if value == null { return ONE }
  number_text(value) + " W"
}

## Format microseconds in the largest readable unit.
export pure microseconds(value: Float?) -> Str {
  guard let found = value else { return ONE }
  if found >= 1000000.0 { return number_text(found / 1000000.0) + " s" }
  if found >= 1000.0 { return number_text(found / 1000.0) + " ms" }
  number_text(found) + " µs"
}

## Format milliseconds.
export pure milliseconds(value: Float?) -> Str {
  if value == null { return ONE }
  count(value) + " ms"
}

## Format elapsed time in a readable unit.
export pure elapsed(value: Float?) -> Str {
  guard let found = value else { return ONE }
  if found < 1000.0 { return f"{found.round() ?? 0} ms" }
  if found < 60000.0 {
    let scaled = found / 1000.0
    let text = scaled.format(precision: if found < 10000.0 { 1 } else { 0 })
    return text + " s"
  }
  if found < 3600000.0 {
    let total = found.floor() ?? 0
    return f"{total / 60000}m {(total % 60000) / 1000}s"
  }
  (found / 3600000.0).format(precision: 1) + " h"
}

## Format a health episode duration in minutes, hours or days.
export pure duration_ms(value: Float?) -> Str {
  guard let found = value else { return ONE }
  let minutes = (found / 60000.0).round() ?? 0
  if minutes < 1 { return "under 1 min" }
  if minutes < 60 { return f"{minutes} min" }
  let hours = minutes / 60
  let rest = minutes % 60
  if hours < 48 { return if rest == 0 { f"{hours} h" } else { f"{hours} h {rest} min" } }
  f"{(hours + 12) / 24} d"
}

## Compact span label used by the time bar.
export pure duration_short(value: Int) -> Str {
  let seconds = (value + 500) / 1000
  if seconds < 90 { return f"{seconds}s" }
  let minutes = (seconds + 30) / 60
  if minutes < 90 { return f"{minutes}m" }
  let hours = (minutes + 30) / 60
  if hours < 48 { return f"{hours}h" }
  f"{(hours + 12) / 24}d"
}

## Relative age of a timestamp.
export pure age(received_at_ms: Int?, now_ms: Int) -> Str {
  guard let received = received_at_ms else { return "never" }
  let seconds_raw = ((now_ms - received).float() / 1000.0).round() ?? 0
  let seconds = if seconds_raw < 0 { 0 } else { seconds_raw }
  if seconds < 5 { return "just now" }
  if seconds < 60 { return f"{seconds}s ago" }
  if seconds < 3600 { return f"{seconds / 60}m ago" }
  if seconds < 86400 { return f"{seconds / 3600}h ago" }
  f"{seconds / 86400}d ago"
}

## Convert epoch milliseconds to UTC calendar fields.
export pure civil_from_ms(ms: Int) -> Calendar {
  let day_ms = 86400000
  var days = ms / day_ms
  var rem = ms % day_ms
  if rem < 0 { days = days - 1; rem = rem + day_ms }
  let hour = rem / 3600000
  let minute = (rem % 3600000) / 60000
  let second = (rem % 60000) / 1000
  let z = days + 719468
  let era = (if z >= 0 { z } else { z - 146096 }) / 146097
  let doe = z - era * 146097
  let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  var year = yoe + era * 400
  let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp = (5 * doy + 2) / 153
  let day = doy - (153 * mp + 2) / 5 + 1
  let month = mp + (if mp < 10 { 3 } else { -9 })
  if month <= 2 { year = year + 1 }
  Calendar(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
}

## Abbreviated month name for a 1-based month.
export pure month_name(month: Int) -> Str {
  MONTHS[month - 1]
}

## Format date and time like the dashboard detail labels.
export pure date_time(ms: Int?) -> Str {
  guard let value = ms else { return ONE }
  let c = civil_from_ms(value)
  f"{month_name(c.month)} {c.day}, {pad2(c.hour)}:{pad2(c.minute)}:{pad2(c.second)}"
}

## Format a calendar moment including the year.
export pure moment(ms: Int?) -> Str {
  guard let value = ms else { return ONE }
  let c = civil_from_ms(value)
  f"{month_name(c.month)} {c.day}, {c.year}, {pad2(c.hour)}:{pad2(c.minute)}"
}

## Format a clock time to seconds.
export pure clock(ms: Int?) -> Str {
  guard let value = ms else { return ONE }
  let c = civil_from_ms(value)
  let hour12 = if c.hour % 12 == 0 { 12 } else { c.hour % 12 }
  let suffix = if c.hour < 12 { "AM" } else { "PM" }
  f"{hour12}:{pad2(c.minute)}:{pad2(c.second)} {suffix}"
}

## Format an axis tick for a span of milliseconds.
export pure axis_time(ms: Int, span_ms: Int) -> Str {
  let day_ms = 86400000
  var rem = ms % day_ms
  if rem < 0 { rem = rem + day_ms }
  let hour = rem / 3600000
  let minute = (rem % 3600000) / 60000
  let second = (rem % 60000) / 1000
  let seconds = if span_ms <= 900000 { ":" + pad2(second) } else { "" }
  let time = f"{pad2(hour)}:{pad2(minute)}{seconds}"
  if span_ms <= 129600000 { return time }
  let c = civil_from_ms(ms)
  f"{month_name(c.month)} {c.day} {time}"
}

## Format a compact clock time for event labels.
export pure range_text(ms: Int, span_ms: Int) -> Str {
  let c = civil_from_ms(ms)
  if span_ms <= 900000 { f"{pad2(c.hour)}:{pad2(c.minute)}:{pad2(c.second)}" } else { f"{pad2(c.hour)}:{pad2(c.minute)}" }
}

## Format two bounds as a UTC comparison span.
export pure span_text(from_ms: Int, to_ms: Int) -> Str {
  let a = civil_from_ms(from_ms)
  let b = civil_from_ms(to_ms)
  let date_a = f"{month_name(a.month)} {a.day}, {a.year}, {pad2(a.hour)}:{pad2(a.minute)}"
  let date_b = if a.year == b.year and a.month == b.month and a.day == b.day {
    f"{pad2(b.hour)}:{pad2(b.minute)} UTC"
  } else {
    f"{month_name(b.month)} {b.day}, {b.year}, {pad2(b.hour)}:{pad2(b.minute)} UTC"
  }
  date_a + " – " + date_b
}

## Human health label.
export pure health_label(health: Str?) -> Str {
  match health {
    "ok" => "OK"
    "elevated" => "Elevated"
    "critical" => "Critical"
    else => ""
  }
}

## Health glyph.
export pure health_glyph(health: Str?) -> Str {
  match health {
    "ok" => "●"
    "elevated" => "▲"
    "critical" => "◆"
    else => ""
  }
}

## Numeric health rank where worse is larger.
export pure health_rank(health: Str?) -> Int {
  match health {
    "ok" => 0
    "elevated" => 1
    "critical" => 2
    else => -1
  }
}

## The worse of two health states.
export pure worse_health(left: Str?, right: Str?) -> Str? {
  if left == null { return right }
  if right == null { return left }
  if health_rank(right) > health_rank(left) { right } else { left }
}

## Classify a value against limits.
export pure health_of(value: Float?, limits: Limits?) -> Str? {
  guard let found = value else { return null }
  guard let bound = limits else { return null }
  let past = if bound.direction == "above" { found >= bound.elevated } else { found <= bound.elevated }
  let past_critical = if bound.direction == "above" { found >= bound.critical } else { found <= bound.critical }
  if past_critical { "critical" } else if past { "elevated" } else { "ok" }
}

## Load average limits derived from CPU count.
export pure load_limits(cpu_count: Float?) -> Limits? {
  guard let cores = cpu_count else { return null }
  if cores < 1.0 { return null }
  Limits(elevated: cores, critical: cores * 2.0, direction: "above")
}

## Memory used limits derived from total bytes.
export pure memory_used_limits(total_bytes: Float?) -> Limits? {
  guard let total = total_bytes else { return null }
  if total <= 0.0 { return null }
  Limits(elevated: total * 0.85, critical: total * 0.95, direction: "above")
}

## Health of a failure share.
export pure failing_health(failed: Float, events: Float) -> Str? {
  if events <= 0.0 { return null }
  let share = failed / events * 100.0
  if share >= 25.0 { return "critical" }
  if share >= 5.0 { return "elevated" }
  "ok"
}

## Health of a probe uptime percentage.
export pure probe_health(up_percent: Float?) -> Str? {
  guard let up = up_percent else { return null }
  if up >= 99.0 { return "ok" }
  if up >= 95.0 { return "elevated" }
  "critical"
}

## Status label of a host.
export pure host_status_label(host: HostStatusInput, last_at_ms: Int?) -> Str {
  if host.retiredAtMs != null { return "retired" }
  if host.revoked { return "revoked" }
  if let freshness = host.freshness {
    match freshness {
      "offline" => { return "offline" }
      "unknown" => { return "unknown" }
      "awaiting-first-observation" => { return "no samples" }
      "stale" => { return "stale" }
      else => {}
    }
  }
  if host.online { return "online" }
  if last_at_ms == null { "no samples" } else { "stale" }
}

## Tone class for a host status label.
export pure host_status_tone(label: Str) -> Str {
  match label {
    "online" => "ok"
    "stale" | "unknown" => "warn"
    "offline" | "revoked" => "bad"
    else => "neutral"
  }
}

## Escape telemetry text through the one helper.
export pure escaped(text: Str) -> Str {
  html.escape(text)
}
