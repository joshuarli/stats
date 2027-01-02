##! The observe application command: totals, buckets, frames and workload groupings.
use display
use hosts
use outcome
use remote
use services

const TEXT_ROWS = 50
const MINUTE_MS = 60000
const RETENTION_MS = 604800000
const RECEIVED_ONLY = "only finished operations that Stats received, by the time each reports; undelivered work is not included, so more may have run"
const FINITE_COMPLETENESS = "this service is finite: Stats sees only what was sent, so it cannot say whether every run finished; judge completeness from the run's own receipts"
const RELEASE_COMPARE_BASIS = "inferred from the time of each release's newest event; descriptive, because the releases may have run different work"
const ONE_RELEASE_BASIS = "a comparison cannot be made, because only one release sent a matching event in this window, and events are kept for 7 days"
const WORKLOAD_GROUPINGS = ["host", "release", "backend", "operation", "outcome"]
const WORKLOAD_FILTER_NAMES = ["host", "release", "backend", "operation", "outcome"]

type Window = {from_ms: Int, to_ms: Int, span: Str?}
type Range = {from_ms: Int, to_ms: Int}

proc time_text(ms: Int?) -> Result[Str, Error] {
  let text = display.timestamp(ms)?
  if text.starts_with("+") and text.split("-")[0].byte_len() == 6 { return Ok("+0" + text[1..]) }
  Ok(text)
}

proc iso_text(ms: Int) -> Result[Str, Error] {
  time_text(ms)
}

pure days_from_civil(year: Int, month: Int, day: Int) -> Int {
  let y = year - (if month <= 2 { 1 } else { 0 })
  let era = y / 400
  let yoe = y - era * 400
  let adjusted = if month > 2 { month - 3 } else { month + 9 }
  let doy = (153 * adjusted + 2) / 5 + day - 1
  let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
  era * 146097 + doe - 719468
}

pure leap(year: Int) -> Bool {
  (year % 4 == 0 and year % 100 != 0) or year % 400 == 0
}

pure days_in_month(year: Int, month: Int) -> Int {
  match month {
    1 => 31, 2 => if leap(year) { 29 } else { 28 }, 3 => 31, 4 => 30,
    5 => 31, 6 => 30, 7 => 31, 8 => 31, 9 => 30, 10 => 31, 11 => 30, else => 31,
  }
}

pure parse_iso(value: Str) -> Int? {
  guard rx"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]{1,3})?)?Z$".matches(value) else { return null }
  let year = (value[0..4].parse_int() ?? -1)
  let month = (value[5..7].parse_int() ?? -1)
  let day = (value[8..10].parse_int() ?? -1)
  let hour = (value[11..13].parse_int() ?? -1)
  let minute = (value[14..16].parse_int() ?? -1)
  return null if year < 0 or month < 1 or month > 12 or day < 1 or day > days_in_month(year, month)
  return null if hour > 23 or minute > 59
  var second = 0
  var millis = 0
  if value.byte_len() > 17 {
    second = value[17..19].parse_int() ?? -1
    return null if second < 0 or second > 59
    let dot = value.find(".")
    if let at = dot {
      let digits = value[at + 1..value.byte_len() - 1]
      let amount = digits.parse_int() ?? -1
      if amount < 0 { return null }
      millis = amount * (if digits.byte_len() == 1 { 100 } else if digits.byte_len() == 2 { 10 } else { 1 })
    }
  }
  let days = days_from_civil(year, month, day)
  days * 86400000 + hour * 3600000 + minute * 60000 + second * 1000 + millis
}

pure exact_time(value: Str, flag: Str) -> Result[Int, Error] {
  let at_ms: Int? = if rx"^(?:[0-9]{1,15}|[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(?::[0-9]{2}(?:\.[0-9]{1,3})?)?Z)$".matches(value) {
    if rx"^[0-9]+$".matches(value) { value.parse_int() ?? null } else { parse_iso(value) }
  } else { null }
  guard let selected = at_ms else {
    return Err(remote.usage(f"--{flag} must be epoch milliseconds or an ISO 8601 UTC time ending in Z"))
  }
  if selected < 0 or selected > 9007199254740991 {
    return Err(remote.usage(f"--{flag} must be epoch milliseconds or an ISO 8601 UTC time ending in Z"))
  }
  Ok(selected)
}

pure trailing_window(context: outcome.Context) -> Result[Window, Error] {
  let span = outcome.option(context, "window") ?? "24h"
  let length = match span { "1h" => 3600000, "6h" => 21600000, "24h" => 86400000, "7d" => 604800000, else => -1 }
  if length < 0 { return Err(remote.usage("--window must be 1h, 6h, 24h, or 7d")) }
  Ok(Window(from_ms: context.now - length, to_ms: context.now, span: span))
}

proc application_window(context: outcome.Context) -> Result[Window, Error] {
  let from = outcome.option(context, "from")
  let to = outcome.option(context, "to")
  if from == null or to == null { return trailing_window(context) }
  let from_ms = exact_time(from ?? "", "from")?
  let to_ms = exact_time(to ?? "", "to")?
  let now_ms = context.now
  if from_ms >= to_ms { return Err(remote.usage("--from must be before --to")) }
  if to_ms > now_ms {
    let now_text = iso_text(now_ms)?
    return Err(remote.usage(f"--to is in the future; events with a future time are rejected at ingest (now is {now_text})"))
  }
  let earliest = now_ms - RETENTION_MS
  if from_ms < earliest {
    let earliest_text = iso_text(earliest)?
    return Err(remote.usage(f"--from is beyond the 7-day observe retention; the earliest start is {earliest_text}"))
  }
  let whole_from = ((from_ms + MINUTE_MS - 1) / MINUTE_MS) * MINUTE_MS
  let whole_to = (to_ms / MINUTE_MS) * MINUTE_MS
  if whole_from >= whole_to { return Err(remote.usage("--from and --to must span at least one whole minute")) }
  Ok(Window(from_ms: whole_from, to_ms: whole_to, span: null))
}

pure decimal(value: Any, what: Str) -> Result[Float, Error] {
  if let Ok(integer) = value.require(Int) {
    fail what if integer < 0
    return Ok(integer.float())
  }
  guard let number = value.require(Float) else { fail what }
  fail what if number < 0.0 or number - number != 0.0
  Ok(number)
}

pure integer(value: Any, what: Str) -> Result[Int, Error] {
  if let Ok(number) = value.require(Int) {
    fail what if number < 0 or number > 9007199254740991
    return Ok(number)
  }
  guard let number = value.require(Float) else { fail what }
  fail what if number < 0.0 or number > 9007199254740991.0
  let result = number.floor()?
  fail what if result.float() != number
  Ok(result)
}

pure nullable_integer(value: Any?, what: Str) -> Result[Int?, Error] {
  if value == null { return Ok(null) }
  Ok(integer(value ?? null, what)?)
}

pure text_of(value: Any, what: Str, limit = 4096) -> Result[Str, Error] {
  guard let text = value.require(Str) ?? null else { fail what }
  fail what if display.width(text) > limit
  Ok(text)
}

pure record_of(value: Any, what: Str) -> Result[Map[Any], Error] {
  guard let row = value.require(Map[Any]) else { fail what }
  Ok(row)
}

pure as_float(value: Any) -> Float? {
  if value == null { return null }
  if let Ok(integer) = value.require(Int) { return integer.float() }
  if let Ok(decimal) = value.require(Float) { return decimal }
  null
}

pure frame_operation(row: Map[Any], what: Str) -> Result[Map[Any], Error] {
  Ok({
    operation: text_of(row.get("operation") ?? null, what + " operation name", 64)?,
    events: integer(row.get("events") ?? null, what + " events")?,
    failed: integer(row.get("failed") ?? null, what + " failures")?,
    durationMsSum: display.json_number(decimal(row.get("durationMsSum") ?? null, what + " duration sum")?),
    durationMsMax: display.json_number(decimal(row.get("durationMsMax") ?? null, what + " duration max")?),
    firstAtMs: integer(row.get("firstAtMs") ?? null, what + " first event")?,
    lastAtMs: integer(row.get("lastAtMs") ?? null, what + " last event")?,
  })
}

pure frame_summary(row: Map[Any]) -> Result[Map[Any], Error] {
  Ok({
    operation: text_of(row.get("operation") ?? null, "external frame operation name", 64)?,
    events: integer(row.get("events") ?? null, "external frame operation events")?,
    failed: integer(row.get("failed") ?? null, "external frame operation failures")?,
    durationMsSum: display.json_number(decimal(row.get("durationMsSum") ?? null, "external frame operation duration sum")?),
    durationMsMax: display.json_number(decimal(row.get("durationMsMax") ?? null, "external frame operation duration max")?),
    firstAtMs: integer(row.get("firstAtMs") ?? null, "external frame operation first event")?,
    lastAtMs: integer(row.get("lastAtMs") ?? null, "external frame operation last event")?,
  })
}

pure decode_frames(value: Any) -> Result[Map[Any], Error] {
  let row = record_of(value, "external frame coverage")?
  let status = text_of(row.get("status") ?? null, "external frame coverage status", 32)?
  let statuses = ["legacy", "complete", "incomplete", "overflow", "sampled-unframed", "mixed"]
  fail "external frame coverage status" unless status in statuses
  guard let complete = (row.get("complete") ?? null).require(Bool) ?? null else { fail "external frame coverage complete" }
  guard let raw_gaps = (row.get("gaps") ?? null).require(List[Any]) ?? null else { fail "external frame coverage gaps" }
  fail "external frame coverage gaps" if raw_gaps.len() > 256
  let gaps: List[Str] = collect {
    for gap in raw_gaps { yield text_of(gap, "external frame coverage gap", 1024)? }
  }
  let frames = integer(row.get("frames") ?? null, "external frame count")?
  let lifetimes = integer(row.get("lifetimes") ?? null, "external frame lifetimes")?
  let raw_totals = row.get("totals") ?? null
  var totals: Any = null
  if raw_totals != null {
    let item = record_of(raw_totals, "external frame totals")?
    totals = {operations: integer(item.get("operations") ?? null, "external frame operations")?, successes: integer(item.get("successes") ?? null, "external frame successes")?, failures: integer(item.get("failures") ?? null, "external frame failures")?}
  }
  let raw_overflow = row.get("overflow") ?? null
  var overflow: Any = null
  if raw_overflow != null {
    let item = record_of(raw_overflow, "external frame overflow")?
    overflow = {series: integer(item.get("series") ?? null, "external frame overflow series")?, count: integer(item.get("count") ?? null, "external frame overflow count")?, failed: integer(item.get("failed") ?? null, "external frame overflow failed")?}
  }
  guard let raw_operations = (row.get("operations") ?? null).require(List[Any]) ?? null else { fail "external frame operations" }
  fail "external frame operations" if raw_operations.len() > 1000
  let operations: List[Map[Any]] = collect {
    for entry in raw_operations {
      let item = record_of(entry, "external frame operation")?
      yield frame_summary(item)?
    }
  }
  guard "firstAtMs" in row else { fail "external frame first" }
  let raw_first = row.get("firstAtMs")?
  var first: Int? = null
  if raw_first != null { first = integer(raw_first, "external frame first")? }
  guard "lastToMs" in row else { fail "external frame last" }
  let raw_last = row.get("lastToMs")?
  var last: Int? = null
  if raw_last != null { last = integer(raw_last, "external frame last")? }
  Ok({status: status, complete: complete, gaps: gaps, frames: frames, lifetimes: lifetimes, totals: totals, overflow: overflow, operations: operations, firstAtMs: first, lastToMs: last})
}

proc decode_operations(value: Any) -> Result[Map[Any], Error] {
  let fields = record_of(value, "external operations")?
  let from_ms = integer(fields.get("fromMs") ?? null, "external operations from")?
  let to_ms = integer(fields.get("toMs") ?? null, "external operations to")?
  guard let raw = (fields.get("operations") ?? null).require(List[Any]) ?? null else { fail "external operations" }
  fail "external operations" if raw.len() > 1000
  let operations: List[Map[Any]] = collect {
    for entry in raw {
      let item = record_of(entry, "external operation")?
      yield {
        operation: text_of(item.get("operation") ?? null, "external operation name", 64)?,
        events: integer(item.get("events") ?? null, "external operation events")?,
        failed: integer(item.get("failed") ?? null, "external operation failures")?,
        durationMsSum: display.json_number(decimal(item.get("durationMsSum") ?? null, "external operation duration sum")?),
        durationMsMax: display.json_number(decimal(item.get("durationMsMax") ?? null, "external operation duration max")?),
        firstAtMs: integer(item.get("firstAtMs") ?? null, "external operation first event")?,
        lastAtMs: integer(item.get("lastAtMs") ?? null, "external operation last event")?,
      }
    }
  }
  var result: Map[Any] = {fromMs: from_ms, toMs: to_ms, operations: operations}
  if "frames" in fields { result = result.set("frames", decode_frames(fields.get("frames") ?? null)?) }
  Ok(result)
}

proc decode_buckets(value: Any) -> Result[Map[Any], Error] {
  let fields = record_of(value, "application summary")?
  let from_ms = integer(fields.get("fromMs") ?? null, "application summary from")?
  let to_ms = integer(fields.get("toMs") ?? null, "application summary to")?
  let step_ms = integer(fields.get("stepMs") ?? null, "application summary step")?
  if from_ms >= to_ms or step_ms == 0 { fail "application summary window" }
  guard let raw = (fields.get("buckets") ?? null).require(List[Any]) ?? null else { fail "application buckets" }
  fail "application buckets" if raw.len() > 120
  let items: List[Map[Any]] = collect {
    for entry in raw {
      let item = record_of(entry, "application bucket")?
      let at = integer(item.get("atMs") ?? null, "application bucket time")?
      fail "application bucket outside its window" if at < from_ms or at >= to_ms
      yield {
        atMs: at,
        events: integer(item.get("events") ?? null, "application bucket events")?,
        failed: integer(item.get("failed") ?? null, "application bucket failed")?,
        cancelled: integer(item.get("cancelled") ?? null, "application bucket cancelled")?,
        status5xx: integer(item.get("status5xx") ?? null, "application bucket 5xx")?,
      }
    }
  }
  Ok({fromMs: from_ms, toMs: to_ms, stepMs: step_ms, items: items})
}

pure optional_int_field(row: Map[Any], key: Str, what: Str) -> Result[Int?, Error] {
  guard key in row else { fail what }
  let raw = row.get(key)?
  if raw == null { return Ok(null) }
  Ok(integer(raw, what)?)
}

proc workload_measures(value: Any) -> Result[Map[Any], Error] {
  let fields = record_of(value, "workload measures")?
  let durations = record_of(fields.get("durations") ?? null, "workload durations")?
  guard let raw_outcomes = (fields.get("outcomes") ?? null).require(List[Any]) ?? null else { fail "workload outcomes" }
  fail "workload outcomes" if raw_outcomes.len() > 16
  let outcomes: List[Map[Any]] = collect {
    for entry in raw_outcomes {
      let item = record_of(entry, "workload outcome")?
      yield {outcome: text_of(item.get("outcome") ?? null, "workload outcome", 32)?, events: integer(item.get("events") ?? null, "workload outcome events")?}
    }
  }
  Ok({
    events: integer(fields.get("events") ?? null, "workload events")?,
    ok: integer(fields.get("ok") ?? null, "workload successes")?,
    outcomes: outcomes,
    moreOutcomes: (fields.get("moreOutcomes") ?? null) == true,
    durations: {
      known: integer(durations.get("known") ?? null, "known durations")?,
      unknown: integer(durations.get("unknown") ?? null, "unknown durations")?,
      medianMs: optional_int_field(durations, "medianMs", "median duration")?,
      p95Ms: optional_int_field(durations, "p95Ms", "p95 duration")?,
      maxMs: optional_int_field(durations, "maxMs", "longest duration")?,
    },
    firstAtMs: integer(fields.get("firstAtMs") ?? null, "first workload")?,
    lastAtMs: integer(fields.get("lastAtMs") ?? null, "last workload")?,
    lastReceivedAtMs: integer(fields.get("lastReceivedAtMs") ?? null, "last workload receipt")?,
  })
}

proc decode_workloads(value: Any, by: Str) -> Result[Map[Any], Error] {
  let fields = record_of(value, "workloads")?
  if (fields.get("by") ?? null) != by or (fields.get("provenance") ?? null) != "application" { fail "workload grouping" }
  let raw_totals = fields.get("totals") ?? null
  var totals: Map[Any]? = null
  if raw_totals != null { totals = workload_measures(raw_totals)? }
  guard let raw_groups = (fields.get("groups") ?? null).require(List[Any]) ?? null else { fail "workload groups" }
  fail "workload groups" if raw_groups.len() > 100
  let groups: List[Map[Any]] = collect {
    for entry in raw_groups {
      let item = record_of(entry, "workload group")?
      let raw_key = item.get("key") ?? null
      let key: Str? = if raw_key == null { null } else { text_of(raw_key, "workload group key", 128)? }
      let measures = workload_measures(entry)?
      yield measures.set("key", key)
    }
  }
  guard let raw_releases = (fields.get("releases") ?? null).require(List[Any]) ?? null else { fail "workload releases" }
  fail "workload releases" if raw_releases.len() > 16
  let releases: List[Map[Any]] = collect {
    for entry in raw_releases {
      let item = record_of(entry, "workload release")?
      yield {release: text_of(item.get("release") ?? null, "workload release", 64)?, events: integer(item.get("events") ?? null, "workload release events")?}
    }
  }
  Ok({
    provenance: "application",
    by: by,
    fromMs: integer(fields.get("fromMs") ?? null, "workloads from")?,
    toMs: integer(fields.get("toMs") ?? null, "workloads to")?,
    requestedFromMs: integer(fields.get("requestedFromMs") ?? null, "workloads requested from")?,
    sampled: (fields.get("sampled") ?? null) == true,
    totals: totals,
    groups: groups,
    groupCount: integer(fields.get("groupCount") ?? null, "workload group count")?,
    releases: releases,
    releaseCount: integer(fields.get("releaseCount") ?? null, "workload release count")?,
  })
}

proc host_name_map(origin: Str) -> Result[Map[Any], Error] {
  let path = "/api/v1/hosts"
  let data = remote.get_json(origin, path)?
  let root = record_of(data, "expected a hosts array")?
  guard let raw_hosts = root.get("hosts")?.require(List[Any]) ?? null else { return Err(remote.contract_failure(path, "expected a hosts array")) }
  let count_value = root.get("retiredHosts") ?? 0
  let retired = match integer(count_value, "invalid retired host count") { Ok(value) => value, Err(problem) => { return Err(remote.contract_failure(path, problem.message)) } }
  let _ = retired
  var result: Map[Any] = {}
  for entry in raw_hosts {
    let decoded = match hosts.decode_json(entry) {
      Ok(value) => value
      Err(problem) => { return Err(remote.contract_failure(path, problem.message)) }
    }
    let id = decoded.get("hostId")?.require(Str)?
    result = result.set(id, decoded)
  }
  Ok(result)
}

proc read_hosts_by_id(origin: Str, host_ids: List[Str]) -> Result[Map[Any], Error] {
  let known = host_name_map(origin)?
  var result: Map[Any] = known
  for host_id in host_ids {
    if host_id in result { continue }
    let path = f"/api/v1/hosts/{host_id}"
    let fetched = remote.get_json(origin, path)
    match fetched {
      Err(problem) => {
        let code = match problem { remote.CliError.Failure {code, ..} => code, else => "" }
        continue when code == "not_found"
        return Err(problem)
      }
      Ok(data) => {
        let decoded = match hosts.decode_json(data) {
          Ok(value) => value
          Err(problem) => { return Err(remote.contract_failure(path, problem.message)) }
        }
        result = result.set(host_id, decoded)
      }
    }
  }
  Ok(result)
}

pure format_fixed(value: Float, precision: Int) -> Result[Str, Error] {
  display.fixed(value, precision)
}

pure ms_text(value: Int) -> Result[Str, Error] {
  if value >= 1000 { return Ok(f"{(value.float() / 1000.0).format(precision: 2)?} s") }
  Ok(f"{value} ms")
}

pure optional_ms(value: Int?) -> Result[Str, Error] {
  guard let amount = value else { return Ok("-") }
  ms_text(amount)
}

pure omitted(total: Int) -> List[Str] {
  if total > TEXT_ROWS { [f"{total - TEXT_ROWS} more rows omitted; use --json"] } else { [] }
}

proc frame_application(frames: Map[Any]) -> Result[List[Str], Error] {
  let status = frames.get("status")?.require(Str)?
  let gap_list = frames.get("gaps")?.require(List[Str])?
  let count_frames = frames.get("frames")?.require(Int)?
  let lifetimes = frames.get("lifetimes")?.require(Int)?
  let first = frames.get("firstAtMs")?.require(Int?)?
  let last = frames.get("lastToMs")?.require(Int?)?
  let span = if first == null or last == null { "no frame time span" } else { f"{time_text(first)?}..{time_text(last)?}" }
  var lines: List[Str] = [f"interval frames: {status} ({count_frames} frames from {lifetimes} lifetimes; {span})"]
  if !gap_list.is_empty() {
    lines += ["frame coverage gaps:"]
    for gap in gap_list[..if gap_list.len() > 20 { 20 } else { gap_list.len() }] { lines += ["- " + gap] }
    if gap_list.len() > 20 { lines += [f"{gap_list.len() - 20} more gaps; use --json"] }
  }
  let raw_totals = frames.get("totals") ?? null
  if raw_totals != null {
    let totals = record_of(raw_totals, "frame totals")?
    let ops = totals.get("operations")?.require(Int)?
    let fails = totals.get("failures")?.require(Int)?
    let successes = totals.get("successes")?.require(Int)?
    lines += [f"frame total: {ops} operations, {fails} failed ({successes} successful)"]
  }
  if status == "sampled-unframed" { return Ok(lines + ["frame-derived metrics are insufficient data: sampledOut events have no frames covering this window"]) }
  if status == "overflow" {
    let raw_overflow = frames.get("overflow") ?? null
    var overflow = ""
    if raw_overflow != null {
      let item = record_of(raw_overflow, "frame overflow")?
      let series = item.get("series")?.require(Int)?
      let count = item.get("count")?.require(Int)?
      let failed = item.get("failed")?.require(Int)?
      overflow = f" ({series} series, {count} operations, {failed} failed overflowed)"
    }
    return Ok(lines + [f"per-operation metrics withheld because frames overflowed{overflow}; the exact total is kept above"])
  }
  let complete = frames.get("complete")?.require(Bool)?
  let operations = frames.get("operations")?.require(List[Map[Any]])?
  if operations.is_empty() {
    if complete { return Ok(lines + ["no operations were recorded in the covered frames"]) }
    return Ok(lines + ["no operations were observed in the available frames; coverage is incomplete, so this is not a zero total for the window"])
  }
  var rows: List[List[Str]] = [[if complete { "operation" } else { "operation (observed)" }, "events", "failed", "failed %", "mean", "max", "last"]]
  for row in operations[..if operations.len() > TEXT_ROWS { TEXT_ROWS } else { operations.len() }] {
    let operation = row.get("operation")?.require(Str)?
    let events = row.get("events")?.require(Int)?
    let failed = row.get("failed")?.require(Int)?
    let sum = as_float(row.get("durationMsSum")?)
    let max = as_float(row.get("durationMsMax")?)
    let last_at = row.get("lastAtMs")?.require(Int)?
    let percent_text = if events == 0 { "-" } else { display.fixed(failed.float() / events.float() * 100.0, 1)? + "%" }
    let mean_value = if sum != null { (sum ?? 0.0) / (if events > 1 { events.float() } else { 1.0 }) } else { 0.0 }
    let max_value = max ?? 0.0
    rows += [[operation, f"{events}", f"{failed}", percent_text, ms_text((mean_value + 0.5).floor()?)?, ms_text((max_value + 0.5).floor()?)?, time_text(last_at)?]]
  }
  lines += services.table_lines(rows)?
  lines += omitted(operations.len())
  if !complete { lines += ["frame coverage is incomplete; these are observed frame counts only and do not prove the full window"] }
  Ok(lines)
}

proc bucket_lines(buckets: Map[Any]) -> Result[List[Str], Error] {
  let step_ms = buckets.get("stepMs")?.require(Int)?
  let items = buckets.get("items")?.require(List[Map[Any]])?
  let failing = [item for item in items if (item.get("failed")?.require(Int)? ?? 0) > 0]
  let step = if step_ms % 60000 == 0 { f"{step_ms / 60000} min" } else { f"{(step_ms.float() / 1000.0).format(precision: 3)?} s" }
  var lines: List[Str] = [f"buckets of {step}: {items.len()} with events, {failing.len()} with failures"]
  if failing.is_empty() { return Ok(lines) }
  let first = failing[0].get("atMs")?.require(Int)?
  let last = failing[failing.len() - 1].get("atMs")?.require(Int)?
  lines += [f"first failing bucket {time_text(first)?}, last {time_text(last)?}"]
  var rows: List[List[Str]] = [["bucket", "events", "failed", "cancelled", "5xx"]]
  for bucket in failing[..if failing.len() > TEXT_ROWS { TEXT_ROWS } else { failing.len() }] {
    let bucket_events = bucket.get("events")?.require(Int)?
    let bucket_failed = bucket.get("failed")?.require(Int)?
    let bucket_cancelled = bucket.get("cancelled")?.require(Int)?
    let bucket_5xx = bucket.get("status5xx")?.require(Int)?
    rows += [[
      time_text(bucket.get("atMs")?.require(Int)?)?,
      f"{bucket_events}",
      f"{bucket_failed}",
      f"{bucket_cancelled}",
      f"{bucket_5xx}",
    ]]
  }
  lines += services.table_lines(rows)?
  if failing.len() > TEXT_ROWS { lines += [f"{failing.len() - TEXT_ROWS} more failing buckets; use --json"] }
  Ok(lines)
}

proc workload_row(label: Str, row: Map[Any]) -> Result[List[Str], Error] {
  let events = row.get("events")?.require(Int)?
  let ok_share = as_float(row.get("okShare")?)
  let outcomes = row.get("outcomes")?.require(List[Map[Any]])?
  let durations = row.get("durations")?.require(Map[Any])?
  let unknown = durations.get("unknown")?.require(Int)?
  let median = durations.get("medianMs")?.require(Int?)?
  let p95 = durations.get("p95Ms")?.require(Int?)?
  let maximum = durations.get("maxMs")?.require(Int?)?
  let outcome_parts: List[Str] = collect {
    for item in outcomes {
      let outcome = item.get("outcome")?.require(Str)?
      let count = item.get("events")?.require(Int)?
      yield outcome + " " + f"{count}"
    }
  }
  let outcome_text = outcome_parts.join(", ")
  let share = display.fixed((ok_share ?? 0.0) * 100.0, 1)? + "%"
  Ok([label, f"{events}", share, outcome_text, optional_ms(median)?, optional_ms(p95)?, optional_ms(maximum)?, f"{unknown}", time_text(row.get("lastAtMs")?.require(Int)?)?, time_text(row.get("lastReceivedAtMs")?.require(Int)?)?])
}

proc render_workloads(payload: Map[Any], by: Str) -> Result[List[Str], Error] {
  let filters = payload.get("filter")?.require(Map[Str])?
  var filter_parts: List[Str] = []
  for name in WORKLOAD_FILTER_NAMES {
    if let Ok(value) = filters.get(name) { filter_parts += [name + " " + value] }
  }
  let filter_text = filter_parts.join(", ")
  let filter_suffix = if filter_text == "" { "" } else { f" ({filter_text})" }
  let from_text = time_text(payload.get("fromMs")?.require(Int)?)?
  let to_text = time_text(payload.get("toMs")?.require(Int)?)?
  var lines: List[Str] = [f"observe application by {by}{filter_suffix}: [{from_text}, {to_text})", RECEIVED_ONLY]
  let totals = payload.get("totals")?.require(Map[Any]?) ?? null
  let groups = payload.get("groups")?.require(List[Map[Any]])?
  if totals == null {
    lines += ["no matching event arrived in this window, which does not prove that nothing ran"]
  } else {
    var rows: List[List[Str]] = [[by, "received", "ok", "outcomes", "median", "p95", "max", "unknown duration", "last event", "last received"]]
    for group in groups[..if groups.len() > TEXT_ROWS { TEXT_ROWS } else { groups.len() }] {
      rows += [workload_row(group_label(group, by)?, group)?]
    }
    rows += [workload_row("all", totals)?]
    lines += services.table_lines(rows)?
    lines += omitted(groups.len())
    let truncated = payload.get("truncated")?.require(Bool)?
    if truncated {
      let group_count = payload.get("groupCount")?.require(Int)?
      let listed_text = f"{groups.len()} of {group_count} groups listed; \"all\" covers every one"
      lines += [listed_text]
    }
  }
  let raw_compare = payload.get("releaseComparison") ?? null
  if raw_compare != null {
    let compare = record_of(raw_compare, "release comparison")?
    let raw_current = compare.get("current")?.require(Str?) ?? null
    let raw_previous = compare.get("previous")?.require(Str?) ?? null
    var current = "-"
    if raw_current != null { current = raw_current ?? "-" }
    var previous = "-"
    if raw_previous != null { previous = raw_previous ?? "-" }
    let basis = compare.get("basis")?.require(Str)?
    lines += [f"current {current}, previous {previous}: {basis}"]
  }
  let raw_silent = payload.get("hostsWithoutEvents") ?? null
  if raw_silent != null {
    for entry in raw_silent.require(List[Map[Any]])? {
      let host_id = entry.get("hostId")?.require(Str)?
      let raw_name = entry.get("name")?.require(Str?) ?? null
      var name = "?"
      if raw_name != null { name = raw_name ?? "?" }
      let state = entry.get("state")?.require(Str)?
      lines += [f"no event from {host_id} {name}, {state}; this does not prove that nothing ran there"]
    }
  }
  if by == "host" { lines += ["a host id is the producer's claim; the ingest token belongs to the service, not to one host"] }
  for limit in payload.get("cannotKnow")?.require(List[Map[Any]])? {
    let question = limit.get("question")?.require(Str)?
    let because = limit.get("because")?.require(Str)?
    lines += [f"cannot be known: {question}, because {because}"]
  }
  Ok(lines)
}

pure group_label(group: Map[Any], by: Str) -> Result[Str, Error] {
  let key = group.get("key")?.require(Str?) ?? null
  if key == null { return Ok(if by == "host" { "(no host named)" } else { "(not a job)" }) }
  let key_text = key ?? ""
  let host_value = group.get("host") ?? null
  if host_value == null { return Ok(key_text) }
  let host = record_of(host_value, "workload host")?
  let listed = host.get("listed")?.require(Bool)?
  if !listed { return Ok(key_text + " not a host of this service") }
  let raw_name = host.get("name")?.require(Str?) ?? null
  var name = "?"
  if raw_name != null { name = raw_name ?? "?" }
  let state = host.get("state")?.require(Str)?
  Ok(f"{key_text} {name}, {state}")
}

proc render_totals(payload: Map[Any]) -> Result[List[Str], Error] {
  let span = payload.get("span")?.require(Str?) ?? null
  let from = time_text(payload.get("fromMs")?.require(Int)?)?
  let to = time_text(payload.get("toMs")?.require(Int)?)?
  let span_text = if span == null { "window" } else { "last " + (span ?? "") }
  var lines: List[Str] = [f"observe application, {span_text}: [{from}, {to})"]
  let raw_frames = payload.get("frames") ?? null
  if raw_frames != null {
    let frames = record_of(raw_frames, "frames")?
    lines += frame_application(frames)?
    lines += bucket_lines(record_of(payload.get("buckets") ?? null, "buckets")?)?
    return Ok(lines)
  }
  let operations = payload.get("operations")?.require(List[Map[Any]])?
  if operations.is_empty() { return Ok(lines + ["no application events in this window"]) }
  var rows: List[List[Str]] = [["operation", "events", "failed", "failed %", "mean", "max", "last"]]
  for row in operations[..if operations.len() > TEXT_ROWS { TEXT_ROWS } else { operations.len() }] {
    let operation = row.get("operation")?.require(Str)?
    let events = row.get("events")?.require(Int)?
    let failed = row.get("failed")?.require(Int)?
    let sum = as_float(row.get("durationMsSum")?)
    let max = as_float(row.get("durationMsMax")?)
    let last_at = row.get("lastAtMs")?.require(Int)?
    let percent_text = if events == 0 { "-" } else { display.fixed(failed.float() / events.float() * 100.0, 1)? + "%" }
    let mean_value = if sum != null { (sum ?? 0.0) / events.float() } else { 0.0 }
    let max_value = max ?? 0.0
    rows += [[operation, f"{events}", f"{failed}", percent_text, ms_text((mean_value + 0.5).floor()?)?, ms_text((max_value + 0.5).floor()?)?, time_text(last_at)?]]
  }
  lines += services.table_lines(rows)?
  lines += omitted(operations.len())
  lines += bucket_lines(record_of(payload.get("buckets") ?? null, "buckets")?)?
  Ok(lines)
}

pure empty_registration() -> Map[Any] {
  {name: null, state: "unknown", profile: null}
}

proc decode_host_registration(host_map: Map[Any], host_id: Str) -> Map[Any] {
  if !(host_id in host_map) { return empty_registration() }
  let host = host_map.get(host_id)?.require(Map[Any])?
  var profile: Any = null
  if let Ok(p) = host.get("profile") {
    if let Ok(pm) = p.require(Map[Any]) {
      if let Ok(v) = pm.get("name") { if let Ok(t) = v.require(Str) { profile = t } }
    }
  }
  var name: Any = null
  if let Ok(v) = host.get("name") { if let Ok(t) = v.require(Str) { name = t } }
  var state: Any = "unknown"
  if let Ok(v) = host.get("state") { if let Ok(t) = v.require(Str) { state = t } }
  {name: name, state: state, profile: profile}
}

proc run_workloads(context: outcome.Context, service: Str, by: Str, span: Window) -> Result[outcome.Outcome, Error] {
  var filter: Map[Str] = {}
  for name in WORKLOAD_FILTER_NAMES {
    let value = outcome.option(context, name)
    if value == null { continue }
    let text = value ?? ""
    let expected = match name {
      "host" => "a host id, h_ and 32 hex digits; see `statsctl hosts`",
      "release" => "a release as the service reports it",
      "backend" => "native, container or any",
      "operation" => "an exact operation name",
      else => "an outcome such as ok, failed, cancelled, timed_out or lost",
    }
    let valid = match name {
      "host" => rx"^h_[0-9a-f]{32}$".matches(text),
      "release" => rx"^[A-Za-z0-9][A-Za-z0-9._:+-]{0,63}$".matches(text),
      "backend" => text in ["native", "container", "any"],
      "operation" => rx"^[a-z][A-Za-z0-9_.-]{0,63}$".matches(text),
      else => rx"^[a-z][a-z0-9_-]{0,31}$".matches(text),
    }
    if !valid { return Err(remote.usage(f"--{name} must be {expected}")) }
    filter = filter.set(name, text)
  }
  var params: List[Str] = [f"from={span.from_ms}", f"to={span.to_ms}", "by=" + remote.url_encode(by)]
  for name in WORKLOAD_FILTER_NAMES {
    if let Ok(value) = filter.get(name) { params += [name + "=" + remote.url_encode(value)] }
  }
  let query = params.join("&")
  let path = f"/api/observe/{service}/external/workloads?{query}"
  let raw_workloads = remote.get_json(context.origin, path)?
  let workloads = match decode_workloads(raw_workloads, by) {
    Ok(value) => value
    Err(problem) => { return Err(remote.contract_failure(path, "invalid observability response: " + problem.message)) }
  }
  let service_path = f"/api/v1/services/{service}"
  let raw_service = remote.get_json(context.origin, service_path)?
  let registered = match services.decode_one(raw_service) {
    Ok(value) => value
    Err(problem) => { return Err(remote.contract_failure(service_path, problem.message)) }
  }
  let host_ids = registered.host_ids
  let lifecycle = if registered.finite { "finite" } else { "continuous" }
  var host_map: Map[Any] = {}
  if by == "host" { host_map = read_hosts_by_id(context.origin, host_ids)? }
  let raw_groups = workloads.get("groups")?.require(List[Map[Any]])?
  let group_count = workloads.get("groupCount")?.require(Int)?
  let truncated = group_count > raw_groups.len()
  let from_ms = workloads.get("fromMs")?.require(Int)?
  let requested_from = workloads.get("requestedFromMs")?.require(Int)?
  let narrowed = from_ms > requested_from
  let joined: List[Map[Any]] = collect {
    for measures in raw_groups {
      let events = measures.get("events")?.require(Int)?
      let ok = measures.get("ok")?.require(Int)?
      let share = if events == 0 { 0.0 } else { ok.float() / events.float() }
      var item = measures.set("okShare", display.json_number(share))
      if by == "host" {
        let key = measures.get("key")?.require(Str?) ?? null
        if key == null {
          item = item.set("host", null)
        } else {
          let listed = key in host_ids
          let registered_host = if listed { decode_host_registration(host_map, key) } else { empty_registration() }
          item = item.set("host", {listed: listed, name: registered_host.get("name")?, state: registered_host.get("state")?, profile: registered_host.get("profile")?})
        }
      }
      yield item
    }
  }
  let filter_host = filter.get("host") ?? null
  let silent: List[Str] = collect {
    for host_id in host_ids {
      if filter_host != null and filter_host != host_id { continue }
      let present = [group for group in raw_groups if (group.get("key")?.require(Str?) ?? null) == host_id]
      yield host_id when present.is_empty()
    }
  }
  var unlisted = 0
  if by == "host" {
    for group in raw_groups {
      let key = group.get("key")?.require(Str?) ?? null
      if key != null and key not in host_ids { unlisted += 1 }
    }
  }
  let sampled = workloads.get("sampled")?.require(Bool)?
  let warnings: List[Map[Any]] = collect {
    if narrowed {
      let now_text = time_text(from_ms)?
      let requested_text = time_text(requested_from)?
      yield {code: "window_narrowed", message: f"events before {now_text} are no longer complete, so the counts start there and not at {requested_text}"}
    }
    if truncated {
      yield {code: "groups_truncated", message: f"{raw_groups.len()} of {group_count} groups are listed; totals cover all of them"}
    }
    if sampled {
      yield {code: "sampled_events", message: "a producer sent only part of its events in this window, so every count is a lower bound; read the exact counts without --by"}
    }
    if unlisted > 0 {
      yield {code: "unlisted_host", message: f"{unlisted} host ids are not among the service's hosts, so they are not joined with a registration"}
    }
  }
  let raw_totals = workloads.get("totals") ?? null
  var totals: Map[Any]? = null
  if raw_totals != null {
    let item = record_of(raw_totals, "workload totals")?
    let events = item.get("events")?.require(Int)?
    let ok = item.get("ok")?.require(Int)?
    let share = if events == 0 { 0.0 } else { ok.float() / events.float() }
    totals = item.set("okShare", display.json_number(share))
  }
  let releases_list = workloads.get("releases")?.require(List[Map[Any]])?
  let version_ids = [item.get("release")?.require(Str)? for item in releases_list]
  var payload: Map[Any] = {
    span: span.span,
    source: "application",
    population: RECEIVED_ONLY,
    undelivered: null,
    lifecycle: lifecycle,
    filter: filter,
  }
  payload = payload
    .set("provenance", workloads.get("provenance")?)
    .set("fromMs", from_ms)
    .set("toMs", workloads.get("toMs")?)
    .set("requestedFromMs", requested_from)
    .set("by", by)
    .set("sampled", sampled)
    .set("groupCount", group_count)
    .set("releases", releases_list)
    .set("releaseCount", workloads.get("releaseCount")?)
    .set("totals", totals)
    .set("groups", joined)
    .set("truncated", truncated)
  if by == "host" and !truncated {
    let silent_rows: List[Map[Any]] = collect {
      for host_id in silent {
        let base = decode_host_registration(host_map, host_id)
        yield {hostId: host_id, name: base.get("name")?, state: base.get("state")?, profile: base.get("profile")?}
      }
    }
    payload = payload.set("hostsWithoutEvents", silent_rows)
  }
  if by == "release" {
    var comparison: Map[Any] = {}
    if raw_groups.is_empty() {
      comparison = {current: null, previous: null, basis: "no release sent a matching event in this window"}
    } else {
      let current = raw_groups[0].get("key")?.require(Str?) ?? null
      let previous = if raw_groups.len() > 1 { raw_groups[1].get("key")?.require(Str?) ?? null } else { null }
      let basis = if raw_groups.len() > 1 { RELEASE_COMPARE_BASIS } else { ONE_RELEASE_BASIS }
      comparison = {current: current, previous: previous, basis: basis}
    }
    payload = payload.set("releaseComparison", comparison)
  }
  var values: Map[Any] = {
    events: if sampled { "truncated" } else { "measured" },
    durations: "measured",
    groups: if truncated { "truncated" } else { "measured" },
    host: "claimed",
    backend: "inferred",
    release: "claimed",
    undelivered: "unavailable",
    perWorkloadUse: "unavailable",
  }
  if by == "release" { values = values.set("releaseComparison", "inferred") }
  payload = payload.set("values", values)
  let cannot: List[Map[Any]] = [
    {question: "CPU, memory or I/O per workload, and so work per CPU-second or which backend is more efficient", because: "no job is accounted for on its own; compare finished jobs, durations and success, and read the machines' use with `statsctl hosts --window`, which is correlated with the machine and never the workload's own"},
    {question: "whether the work was useful or the workloads equivalent", because: "an event says that something finished, how, and after how long, not what it was"},
    {question: "how much work ran, or how much was not delivered, on a host or for the service", because: if lifecycle == "finite" { FINITE_COMPLETENESS } else { "an event that never arrived leaves no trace here" }},
  ]
  payload = payload.set("cannotKnow", cannot)
  let lines = render_workloads(payload, by)?
  let meta: Map[Any] = {
    project: service,
    windows: [{fromMs: from_ms, toMs: workloads.get("toMs")?.require(Int)?}],
    identities: {deploymentIds: [], versionIds: version_ids},
    units: {events: "finished operations that Stats received", "*Ms": "milliseconds", okShare: "ok events divided by received events"},
    coverage: {events: if sampled { "sampled" } else if narrowed { "narrowed" } else { "every stored event" }, delivery: "not proven"},
  }
  let with_warnings = if warnings.is_empty() { meta } else { meta.set("warnings", warnings) }
  Ok(outcome.result(payload, lines, with_warnings))
}

## Run observe application with totals or workload grouping.
export proc execute(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let service = outcome.option(context, "service") ?? ""
  if !rx"^[a-z][a-z0-9-]{0,31}$".matches(service) {
    return Err(remote.usage("--service must be 1-32 lowercase letters, digits, or hyphens, starting with a letter"))
  }
  let span = application_window(context)?
  let by = outcome.option(context, "by")
  if let grouping = by {
    if grouping not in WORKLOAD_GROUPINGS {
      return Err(remote.usage("--by must be one of host, release, backend, operation, outcome"))
    }
    return run_workloads(context, service, grouping, span)
  }
  for filter in WORKLOAD_FILTER_NAMES {
    if outcome.option(context, filter) != null { return Err(remote.usage(f"--{filter} needs --by")) }
  }
  let query = f"from={span.from_ms}&to={span.to_ms}"
  let ops_path = f"/api/observe/{service}/external/operations?{query}"
  let bucket_path = f"/api/observe/{service}/external/telemetry/summary?{query}"
  let raw_operations = remote.get_json(context.origin, ops_path)?
  let totals = match decode_operations(raw_operations) {
    Ok(value) => value
    Err(problem) => { return Err(remote.contract_failure(ops_path, "invalid observability response: " + problem.message)) }
  }
  let raw_buckets = remote.get_json(context.origin, bucket_path)?
  let buckets = match decode_buckets(raw_buckets) {
    Ok(value) => value
    Err(problem) => { return Err(remote.contract_failure(bucket_path, "invalid observability response: " + problem.message)) }
  }
  let totals_from = totals.get("fromMs")?.require(Int)?
  let totals_to = totals.get("toMs")?.require(Int)?
  let bucket_from = buckets.get("fromMs")?.require(Int)?
  let bucket_to = buckets.get("toMs")?.require(Int)?
  if span.span == null and (bucket_from != totals_from or bucket_to != totals_to) {
    let tf = time_text(totals_from)?
    let tt = time_text(totals_to)?
    let bf = time_text(bucket_from)?
    let bt = time_text(bucket_to)?
    return Err(remote.transport("contract", f"the totals cover [{tf}, {tt}) but the buckets cover [{bf}, {bt})"))
  }
  var payload: Map[Any] = {
    span: span.span,
    fromMs: totals_from,
    toMs: totals_to,
    source: "application",
    buckets: buckets,
    operations: totals.get("operations")?,
  }
  if "frames" in totals { payload = payload.set("frames", totals.get("frames")?) }
  let meta: Map[Any] = {project: service, windows: [{fromMs: totals_from, toMs: totals_to}]}
  let lines = render_totals(payload)?
  Ok(outcome.result(payload, lines, meta))
}
