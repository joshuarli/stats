##! The verify command: policy decisions over a service deployment comparison.
use display
use outcome
use policy
use remote
use services

const CAVEAT = "Resource levels and per-work ratios are descriptive, not causal. A per-work ratio is shown only when the resource is attributable and the work counter is complete; otherwise it is unavailable. Service CPU and I/O per work unit divide by observed work: producer drops, rejected batches and sequence gaps are not recorded, so completion is unproven."
const MEASUREMENT_REVISION = "1"
const LEVEL_SOURCES = ["hosts", "cgroup", "probe", "application"]
const VERDICTS = ["improved", "regressed", "unchanged", "insufficient-data", "confounded"]
const REASON_CODES = ["unsettled", "disabled", "not-ready", "expired", "truncated", "stale-history", "split", "baseline-missing", "baseline-split", "overlap", "no-data"]
const METRIC_REASON_CODES = ["application-truncated", "application-unavailable", "application-gap"]
const PENDING_CODES = ["not-ready", "unsettled", "stale-history"]
const DATA_CODES = ["no-data", "expired", "truncated"]
const COVERAGE_BOUND = ["improved", "unchanged", "insufficient-data"]
const UNRECORDED = ["producer-drops", "rejected-batches", "sequence-gaps"]
const UUID = "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"

type Side = {name: Str, coverage: Map[Any]}

proc time_text(ms: Int?) -> Result[Str, Error] {
  let text = display.timestamp(ms)?
  if text.starts_with("+") and text.split("-")[0].byte_len() == 6 { return Ok("+0" + text[1..]) }
  Ok(text)
}

pure record(value: Any, what: Str) -> Result[Map[Any], Error] {
  guard let row = value.require(Map[Any]) else { fail what }
  Ok(row)
}

pure string(value: Any, what: Str, limit = 1000) -> Result[Str, Error] {
  guard let text = value.require(Str) ?? null else { fail what }
  fail what if display.width(text) > limit
  Ok(text)
}

pure nullable_string_field(row: Map[Any], key: Str, what: Str, limit = 1000) -> Result[Unit, Error] {
  guard key in row else { fail what }
  let value = row.get(key)?
  if value == null { return Ok(()) }
  let _ = string(value, what, limit)?
  Ok(())
}

pure finite_number(value: Any, what: Str) -> Result[Float, Error] {
  if let Ok(integer) = value.require(Int) { return Ok(integer.float()) }
  guard let decimal = value.require(Float) else { fail what }
  fail what if decimal - decimal != 0.0
  Ok(decimal)
}

pure number_field(row: Map[Any], key: Str, what: Str) -> Result[Float, Error] {
  guard key in row else { fail what }
  finite_number(row.get(key)?, what)
}

pure nullable_number_field(row: Map[Any], key: Str, what: Str) -> Result[Unit, Error] {
  guard key in row else { fail what }
  let value = row.get(key)?
  if value == null { return Ok(()) }
  let _ = finite_number(value, what)?
  Ok(())
}

pure integer_value(value: Any, what: Str, max = 9007199254740991) -> Result[Int, Error] {
  if let Ok(integer) = value.require(Int) {
    fail what if integer < 0 or integer > max
    return Ok(integer)
  }
  guard let decimal = value.require(Float) else { fail what }
  fail what if decimal < 0.0 or decimal > max.float()
  let result = decimal.floor()?
  fail what if result.float() != decimal
  Ok(result)
}

pure time_field(row: Map[Any], key: Str, what: Str, allow_negative = false) -> Result[Int, Error] {
  guard key in row else { fail what }
  let raw = row.get(key)?
  if let Ok(integer) = raw.require(Int) {
    fail what if (!allow_negative and integer < 0) or integer > 8640000000000000
    return Ok(integer)
  }
  guard let decimal = raw.require(Float) else { fail what }
  fail what if (!allow_negative and decimal < 0.0) or decimal > 8640000000000000.0
  let result = decimal.floor()?
  fail what if result.float() != decimal
  Ok(result)
}

pure bool_field(row: Map[Any], key: Str, what: Str) -> Result[Bool, Error] {
  guard key in row else { fail what }
  guard let value = row.get(key)?.require(Bool) ?? null else { fail what }
  Ok(value)
}

pure string_list(row: Map[Any], key: Str, limit: Int, item_limit: Int, what: Str) -> Result[List[Str], Error] {
  guard key in row else { fail what }
  guard let raw = row.get(key)?.require(List[Any]) ?? null else { fail what }
  fail what if raw.len() > limit
  let result: List[Str] = collect {
    for item in raw { yield string(item, what, item_limit)? }
  }
  Ok(result)
}

pure nullable_number_check(row: Map[Any], key: Str, what: Str) -> Result[Unit, Error] {
  guard key in row else { fail what }
  let value = row.get(key)?
  if value == null { return Ok(()) }
  let _ = finite_number(value, what)?
  Ok(())
}

pure normalize_number_any(value: Any) -> Any {
  if value == null { return null }
  if let Ok(integer) = value.require(Int) { return integer }
  if let Ok(decimal) = value.require(Float) { return display.json_number(decimal) }
  value
}

pure optional_json_number(value: Float?) -> Any {
  guard let found = value else { return null }
  display.json_number(found)
}

proc decode_metric(value: Any, unit_limit = 100000) -> Result[Map[Any], Error] {
  let metric = record(value, "invalid deployment response")?
  guard let verdict = (metric.get("verdict") ?? null).require(Str) ?? null else { fail "invalid comparison verdict" }
  fail "invalid comparison verdict" unless verdict in VERDICTS
  let name = string(metric.get("metric") ?? null, "invalid deployment string")?
  let label = string(metric.get("label") ?? null, "invalid deployment string")?
  let unit = string(metric.get("unit") ?? null, "invalid deployment string", unit_limit)?
  nullable_number_check(metric, "before", "invalid deployment number")?
  nullable_number_check(metric, "after", "invalid deployment number")?
  nullable_number_check(metric, "delta", "invalid deployment number")?
  nullable_number_check(metric, "deltaPercent", "invalid deployment number")?
  var result: Map[Any] = {metric: name, label: label, unit: unit, before: normalize_number_any(metric.get("before")?), after: normalize_number_any(metric.get("after")?), delta: normalize_number_any(metric.get("delta")?), deltaPercent: normalize_number_any(metric.get("deltaPercent")?), verdict: verdict}
  if "supersededBy" in metric { result = result.set("supersededBy", string(metric.get("supersededBy") ?? null, "invalid deployment string", 64)?) }
  if "reason" in metric { result = result.set("reason", string(metric.get("reason") ?? null, "invalid deployment string", 1000)?) }
  if "reasonCode" in metric {
    let code = string(metric.get("reasonCode") ?? null, "invalid metric reason code")?
    fail "invalid metric reason code" unless code in METRIC_REASON_CODES
    result = result.set("reasonCode", code)
  }
  if "basis" in metric {
    fail "invalid metric basis" unless (metric.get("basis") ?? null) == "observed-work"
    result = result.set("basis", "observed-work")
  }
  Ok(result)
}

proc decode_side(value: Any) -> Result[Map[Any], Error] {
  let side = record(value, "invalid deployment response")?
  let raw_id = side.get("deploymentId") ?? null
  var deployment_id: Str? = null
  if raw_id != null { deployment_id = string(raw_id, "invalid deployment string", 36)? }
  let from_ms = time_field(side, "fromMs", "invalid deployment time")?
  let to_ms = time_field(side, "toMs", "invalid deployment time")?
  fail "invalid comparison side" if to_ms <= from_ms
  guard let raw_versions = side.get("versionIds")?.require(List[Any]) ?? null else { fail "invalid deployment array" }
  fail "invalid deployment array" if raw_versions.len() > 2
  let versions: List[Str] = collect { for item in raw_versions { yield string(item, "invalid deployment string", 128)? } }
  Ok({deploymentId: deployment_id, versionIds: versions, fromMs: from_ms, toMs: to_ms})
}

proc decode_spec(value: Any) -> Result[Map[Any], Error] {
  let spec = record(value, "invalid deployment response")?
  Ok({before: decode_side(spec.get("before") ?? null)?, after: decode_side(spec.get("after") ?? null)?})
}

proc decode_numbered_measure(value: Any, what: Str) -> Result[Unit, Error] {
  let row = record(value, what)?
  let _ = number_field(row, "total", what)?
  let _ = bool_field(row, "complete", what)?
  nullable_number_field(row, "durationPerUnitMs", what)?
  nullable_number_field(row, "cpuPerUnit", what)?
  nullable_number_field(row, "ioPerUnit", what)?
  guard "reason" in row else { fail what }
  let reason = row.get("reason")?
  if reason != null { let _ = string(reason, what, 1000)? }
  let _ = string(row.get("key") ?? null, what, 32)?
  Ok(())
}

proc decode_work_side(value: Any) -> Result[Map[Any], Error] {
  let side = record(value, "invalid deployment response")?
  let _ = number_field(side, "successes", "invalid deployment number")?
  let _ = number_field(side, "failures", "invalid deployment number")?
  nullable_number_field(side, "failureRate", "invalid deployment number")?
  nullable_number_field(side, "meanDurationMs", "invalid deployment number")?
  nullable_number_field(side, "throughputPerMinute", "invalid deployment number")?
  guard let raw_work = side.get("work")?.require(List[Any]) ?? null else { fail "invalid deployment array" }
  fail "invalid deployment array" if raw_work.len() > 16
  for item in raw_work { decode_numbered_measure(item, "invalid service number")? }
  guard let raw_buckets = side.get("buckets")?.require(List[Any]) ?? null else { fail "invalid deployment array" }
  fail "invalid deployment array" if raw_buckets.len() > 10000
  for item in raw_buckets {
    let row = record(item, "invalid deployment response")?
    let _ = time_field(row, "atMs", "invalid service time")?
    let _ = number_field(row, "successes", "invalid service number")?
    let _ = number_field(row, "failures", "invalid service number")?
  }
  Ok(side)
}

proc decode_work(value: Any) -> Result[List[Map[Any]], Error] {
  guard let raw = value.require(List[Any]) ?? null else { fail "invalid service array" }
  fail "invalid service array" if raw.len() > 64
  let result: List[Map[Any]] = collect {
    for item in raw {
      let row = record(item, "invalid deployment response")?
      let _ = string(row.get("operation") ?? null, "invalid service string", 64)?
      let before = decode_work_side(row.get("before") ?? null)?
      let after = decode_work_side(row.get("after") ?? null)?
      yield {operation: string(row.get("operation") ?? null, "invalid service string", 64)?, before: before, after: after}
    }
  }
  Ok(result)
}

pure producer_coverage(value: Any) -> Result[Map[Any], Error] {
  let fields = record(value, "invalid observability response: producer coverage")?
  let state = string(fields.get("state") ?? null, "invalid observability response: producer coverage state")?
  fail "invalid observability response: producer coverage state" unless state in ["sufficient", "insufficient", "unknown"]
  let reason = string(fields.get("reason") ?? null, "invalid observability response: producer coverage reason")?
  let from_ms = integer_value(fields.get("fromMs") ?? null, "invalid observability response: producer coverage from")?
  let to_ms = integer_value(fields.get("toMs") ?? null, "invalid observability response: producer coverage to")?
  guard "expected" in fields else { fail "invalid observability response: expected producers" }
  var expected: Int? = null
  let raw_expected = fields.get("expected")?
  if raw_expected != null { expected = integer_value(raw_expected, "invalid observability response: expected producers")? }
  guard "basis" in fields else { fail "invalid observability response: producer coverage basis" }
  var basis: Str? = null
  let raw_basis = fields.get("basis")?
  if raw_basis != null {
    let text = string(raw_basis, "invalid observability response: producer coverage basis")?
    fail "invalid observability response: producer coverage basis" unless text in ["declared", "previous-window", "recent-lifetimes"]
    basis = text
  }
  let reported = integer_value(fields.get("reported") ?? null, "invalid observability response: reported producers")?
  let unframed = integer_value(fields.get("unframed") ?? null, "invalid observability response: unframed producers")?
  let missing = record(fields.get("missing") ?? null, "invalid observability response: missing producers")?
  let count = integer_value(missing.get("count") ?? null, "invalid observability response: missing producer count")?
  let unidentified = integer_value(missing.get("unidentified") ?? null, "invalid observability response: unidentified producers")?
  guard let raw_products = missing.get("producers")?.require(List[Any]) ?? null else { fail "invalid observability response: silent producers" }
  fail "invalid observability response: silent producers" if raw_products.len() > 20
  let producers: List[Map[Any]] = collect {
    for item in raw_products {
      let row = record(item, "invalid observability response: silent producer")?
      yield {
        id: string(row.get("id") ?? null, "invalid observability response: silent producer id", 64)?,
        startedAtMs: integer_value(row.get("startedAtMs") ?? null, "invalid observability response: silent producer start")?,
        lastReportedMs: integer_value(row.get("lastReportedMs") ?? null, "invalid observability response: silent producer last report")?,
        silentMs: integer_value(row.get("silentMs") ?? null, "invalid observability response: silent producer time")?,
      }
    }
  }
  Ok({state: state, reason: reason, fromMs: from_ms, toMs: to_ms, expected: expected, basis: basis, reported: reported, unframed: unframed, missing: {count: count, unidentified: unidentified, producers: producers}})
}

pure window_coverage(value: Any) -> Result[Map[Any], Error] {
  let row = record(value, "invalid observability response: window coverage")?
  let completeness = string(row.get("completeness") ?? null, "invalid application completeness", 32)?
  fail "invalid application completeness" unless completeness in ["unproven", "gaps-observed", "complete"]
  guard let raw_unrecorded = row.get("unrecorded")?.require(List[Any]) ?? null else { fail "invalid unrecorded coverage evidence" }
  fail "invalid unrecorded coverage evidence" if raw_unrecorded.len() > 3
  let unrecorded: List[Str] = collect {
    for item in raw_unrecorded {
      let text = string(item, "invalid unrecorded coverage evidence", 32)?
      fail "invalid unrecorded coverage evidence" unless text in UNRECORDED
      yield text
    }
  }
  Ok({
    buckets: number_field(row, "buckets", "invalid service number")?,
    bucketsWithEvents: number_field(row, "bucketsWithEvents", "invalid service number")?,
    emptyBucketsWhileUp: number_field(row, "emptyBucketsWhileUp", "invalid service number")?,
    completeness: completeness,
    unrecorded: unrecorded,
  })
}

pure application_coverage(value: Any) -> Result[Any, Error] {
  if value == null { return Ok(null) }
  let row = record(value, "invalid observability response: application coverage")?
  Ok({before: window_coverage(row.get("before") ?? null)?, after: window_coverage(row.get("after") ?? null)?})
}

pure application_suppression(value: Any) -> Result[Any, Error] {
  if value == null { return Ok(null) }
  let row = record(value, "invalid observability response: application suppression")?
  let code = string(row.get("code") ?? null, "invalid application suppression", 64)?
  fail "invalid application suppression" unless code in ["application-truncated", "application-unavailable"]
  let detail = string(row.get("detail") ?? null, "invalid service string", 200)?
  Ok({code: code, detail: detail})
}

proc decode_comparison(value: Any, deployment_id: Str, window: Str) -> Result[Map[Any], Error] {
  let item = record(value, "invalid deployment response")?
  if (item.get("deploymentId") ?? null) != deployment_id or (item.get("window") ?? null) != window { fail "deployment comparison mismatch" }
  let duration = match window { "1h" => 3600000, "6h" => 21600000, else => 86400000 }
  let before = record(item.get("before") ?? null, "invalid deployment response")?
  let after = record(item.get("after") ?? null, "invalid deployment response")?
  let before_from = time_field(before, "fromMs", "invalid deployment time")?
  let before_to = time_field(before, "toMs", "invalid deployment time")?
  let after_from = time_field(after, "fromMs", "invalid deployment time")?
  let after_to = time_field(after, "toMs", "invalid deployment time")?
  fail "invalid comparison duration" if before_to - before_from != duration or after_to - after_from != duration
  let ready_at = time_field(item, "readyAtMs", "invalid deployment time")?
  let work = if "work" in item { decode_work(item.get("work")?)? } else { [] }
  var metric_limit = 12
  for summary in work {
    let before_side = summary.get("before")?.require(Map[Any])?
    let after_side = summary.get("after")?.require(Map[Any])?
    var keys: List[Str] = []
    for side in [before_side, after_side] {
      for entry in side.get("work")?.require(List[Map[Any]])? {
        let key = entry.get("key")?.require(Str)?
        if key not in keys { keys += [key] }
      }
    }
    metric_limit += 2 + keys.len() * 3
  }
  guard let raw_metrics = item.get("metrics")?.require(List[Any]) ?? null else { fail "invalid deployment array" }
  fail "invalid deployment array" if raw_metrics.len() > metric_limit
  let metrics: List[Map[Any]] = collect {
    for raw in raw_metrics { yield decode_metric(raw)? }
  }
  let reasons = string_list(item, "reasons", 20, 1000, "invalid deployment string")?
  guard let raw_codes = item.get("reasonCodes")?.require(List[Any]) ?? null else { fail "invalid deployment array" }
  fail "invalid deployment array" if raw_codes.len() > 20
  let reason_codes: List[Str] = collect {
    for raw in raw_codes {
      let code = string(raw, "invalid comparison reason code", 32)?
      fail "invalid comparison reason code" unless code in REASON_CODES
      yield code
    }
  }
  let warnings = string_list(item, "warnings", 20, 1000, "invalid deployment string")?
  let spec = decode_spec(item.get("spec") ?? null)?
  guard let raw_hosts = item.get("hostIds")?.require(List[Any]) ?? null else { fail "invalid service array" }
  fail "invalid service array" if raw_hosts.len() > 200
  let host_ids: List[Str] = collect {
    for raw in raw_hosts {
      let id = string(raw, "invalid service host id", 34)?
      fail "invalid service host id" unless rx"^h_[0-9a-f]{32}$".matches(id)
      yield id
    }
  }
  guard let raw_sources = item.get("sources")?.require(List[Any]) ?? null else { fail "invalid service array" }
  fail "invalid service array" if raw_sources.len() > 4
  let sources: List[Map[Any]] = collect {
    for raw in raw_sources {
      let row = record(raw, "invalid service source")?
      let source = string(row.get("source") ?? null, "invalid service source", 32)?
      fail "invalid service source" unless source in LEVEL_SOURCES
      let status = string(row.get("status") ?? null, "invalid service source", 32)?
      fail "invalid service source" unless status in ["available", "unavailable"]
      yield {source: source, status: status, detail: string(row.get("detail") ?? null, "invalid service string", 200)?}
    }
  }
  guard "applicationSuppression" in item else { fail "invalid deployment response" }
  let suppression = application_suppression(item.get("applicationSuppression")?)?
  guard "applicationCoverage" in item else { fail "invalid deployment response" }
  let coverage = application_coverage(item.get("applicationCoverage")?)?
  let raw_producers = item.get("producerCoverage") ?? null
  var producers: Any = null
  if raw_producers != null {
    let row = record(raw_producers, "invalid observability response: producer coverage")?
    let before_cov = producer_coverage(row.get("before") ?? null)?
    let after_cov = producer_coverage(row.get("after") ?? null)?
    guard let raw_observed = row.get("observed")?.require(List[Any]) ?? null else { fail "invalid observability response: producer coverage" }
    let observed: List[Map[Any]] = collect { for raw in raw_observed { yield decode_metric(raw, 64)? } }
    producers = {before: before_cov, after: after_cov, observed: observed}
  }
  Ok({
    deploymentId: deployment_id,
    window: window,
    before: {fromMs: before_from, toMs: before_to},
    after: {fromMs: after_from, toMs: after_to},
    readyAtMs: ready_at,
    spec: spec,
    reasons: reasons,
    reasonCodes: reason_codes,
    warnings: warnings,
    metrics: metrics,
    hostIds: host_ids,
    sources: sources,
    work: work,
    applicationSuppression: suppression,
    applicationCoverage: coverage,
    producerCoverage: producers,
  })
}

pure as_float(value: Any) -> Float? {
  if value == null { return null }
  if let Ok(integer) = value.require(Int) { return integer.float() }
  if let Ok(decimal) = value.require(Float) { return decimal }
  null
}

pure as_str(value: Any) -> Str? {
  if value == null { return null }
  if let Ok(text) = value.require(Str) { return text }
  null
}

pure as_bool(value: Any) -> Bool {
  if value == null { return false }
  (value.require(Bool) ?? false)
}

pure metric_name_for(policy_map: Map[Any]) -> Str {
  let metric = policy_map.get("metric")?.require(Str)? ?? ""
  let operation = as_str(policy_map.get("operation")?)
  if operation == null { return metric }
  let op = operation ?? ""
  let work = as_str(policy_map.get("work")?)
  if metric == "application.duration" { return f"application.{op}.duration" }
  if metric == "application.failure" { return f"application.{op}.failure" }
  let key = work ?? ""
  let suffix = if metric == "application.durationPerWork" { "duration" } else if metric == "application.cpuPerWork" { "cpu" } else { "io" }
  f"application.{op}.{key}.{suffix}"
}

pure policy_source(policy_map: Map[Any]) -> Str? {
  if as_str(policy_map.get("operation")?) != null { return "application" }
  let metric = policy_map.get("metric")?.require(Str)? ?? ""
  policy.source_for(metric)
}

pure find_metric(metrics: List[Map[Any]], name: Str) -> Map[Any]? {
  for item in metrics { if (item.get("metric") ?? null) == name { return item } }
  null
}

proc missing_producers_text(missing: Map[Any]) -> Result[Str, Error] {
  let producers = missing.get("producers")?.require(List[Map[Any]])?
  var parts: List[Str] = collect {
    for item in producers {
      let id = item.get("id")?.require(Str)?
      let seen = item.get("lastReportedMs")?.require(Int)?
      yield f"{id} last reported {time_text(seen)?}"
    }
  }
  let unidentified = missing.get("unidentified")?.require(Int)?
  if unidentified != 0 { parts += [f"{unidentified} not identified by any frame in this read"] }
  Ok(parts.join("; "))
}

proc coverage_text(coverage: Map[Any]) -> Result[Str, Error] {
  let state = coverage.get("state")?.require(Str)?
  let reason = coverage.get("reason")?.require(Str)?
  let missing = coverage.get("missing")?.require(Map[Any])?
  let count = missing.get("count")?.require(Int)?
  let base = f"{state} ({reason})"
  if count == 0 { return Ok(base) }
  Ok(base + "; missing: " + missing_producers_text(missing)?)
}

pure number_text(value: Float?) -> Result[Str, Error] {
  guard let raw = value else { return Ok("unavailable") }
  if raw == 0.0 { return Ok("0") }
  let formatted = raw.format(precision: 4)?
  var trimmed = formatted
  if "." in trimmed {
    while trimmed.ends_with("0") { trimmed = trimmed[..trimmed.byte_len() - 1] }
    if trimmed.ends_with(".") { trimmed = trimmed[..trimmed.byte_len() - 1] }
  }
  if trimmed == "-0" { return Ok("0") }
  Ok(trimmed)
}

pure target_number(value: Any) -> Result[Str, Error] {
  number_text(as_float(value))
}

proc decide_service(policy_map: Map[Any], comparison: Map[Any], now_ms: Int) -> Result[Map[Any], Error] {
  let reason_codes = comparison.get("reasonCodes")?.require(List[Str])?
  let reasons_source = comparison.get("reasons")?.require(List[Str])?
  let ready_at = comparison.get("readyAtMs")?.require(Int)?
  let metrics = comparison.get("metrics")?.require(List[Map[Any]])?
  let raw_producers = comparison.get("producerCoverage") ?? null
  let producers: Map[Any]? = if raw_producers == null { null } else { raw_producers.require(Map[Any])? }
  var short: List[Side] = []
  if let found = producers {
    let before_cov = found.get("before")?.require(Map[Any])?
    let after_cov = found.get("after")?.require(Map[Any])?
    if (before_cov.get("state") ?? null) == "insufficient" { short += [Side(name: "before", coverage: before_cov)] }
    if (after_cov.get("state") ?? null) == "insufficient" { short += [Side(name: "after", coverage: after_cov)] }
  }
  let expected_name = metric_name_for(policy_map)
  var found = find_metric(metrics, expected_name)
  if found == null and !short.is_empty() {
    if let producer_map = producers {
      let observed = producer_map.get("observed")?.require(List[Map[Any]])?
      found = find_metric(observed, expected_name)
    }
  }
  var row: Map[Any]? = found
  if !short.is_empty() {
    if let candidate = found {
      if (candidate.get("basis") ?? null) == "observed-work" { row = null }
    }
  }
  let blocking = [code for code in reason_codes if code not in DATA_CODES and code not in PENDING_CODES]
  let pending_codes = [code for code in reason_codes if code in PENDING_CODES]
  let pending = now_ms < ready_at or !pending_codes.is_empty()
  var before_value: Float? = null
  var after_value: Float? = null
  var source_verdict = if pending { "pending" } else { "insufficient-data" }
  if let chosen = row {
    if !pending {
      before_value = as_float(chosen.get("before")?)
      after_value = as_float(chosen.get("after")?)
      let raw_verdict = chosen.get("verdict")?.require(Str)? ?? "insufficient-data"
      if raw_verdict == "confounded" and blocking.is_empty() { source_verdict = "insufficient-data" } else { source_verdict = raw_verdict }
    }
  }
  let floor_value = as_float(policy_map.get("floor")?) ?? 0.0
  let min_change = as_float(policy_map.get("minChangePercent")?) ?? 0.0
  let direction = policy_map.get("direction")?.require(Str)? ?? "decrease"
  let metric = policy_map.get("metric")?.require(Str)? ?? ""
  var delta: Float? = null
  var delta_percent: Float? = null
  if before_value != null and after_value != null {
    let before_num = before_value ?? 0.0
    let after_num = after_value ?? 0.0
    delta = after_num - before_num
    if before_num != 0.0 { delta_percent = (after_num - before_num) / before_num * 100.0 }
  }
  var judged_verdict = "insufficient-data"
  if source_verdict in ["confounded", "insufficient-data", "pending"] or delta == null {
    judged_verdict = if source_verdict == "confounded" or source_verdict == "pending" { source_verdict } else { "insufficient-data" }
  } else {
    let delta_value = delta ?? 0.0
    let material = delta_value.abs() >= floor_value and (delta_percent == null or (delta_percent ?? 0.0).abs() >= min_change)
    if !material {
      judged_verdict = "unchanged"
    } else {
      let better = if direction == "decrease" { delta_value < 0.0 } else { delta_value > 0.0 }
      judged_verdict = if better { "improved" } else { "regressed" }
    }
  }
  var target: Map[Any] = {
    metric: metric, direction: direction, floor: display.json_number(floor_value), minChangePercent: display.json_number(min_change),
    before: optional_json_number(before_value), after: optional_json_number(after_value), delta: optional_json_number(delta), deltaPercent: optional_json_number(delta_percent), verdict: judged_verdict,
  }
  let uncovered = !short.is_empty() and judged_verdict in COVERAGE_BOUND
  if uncovered { target = target.set("verdict", "insufficient-coverage") }
  let target_verdict = target.get("verdict")?.require(Str)?
  var reasons: List[Map[Any]] = []
  for side in short {
    let coverage = side.coverage
    let coverage_reason = coverage.get("reason")?.require(Str)?
    let missing = coverage.get("missing")?.require(Map[Any])?
    let missing_text = missing_producers_text(missing)?
    reasons += [{code: "insufficient-coverage", message: f"{side.name} the deployment {coverage_reason}: {missing_text}"}]
  }
  if pending {
    var message = "waiting for the after window to settle"
    for index in range(reasons_source.len()) {
      if index < reason_codes.len() and reason_codes[index] in PENDING_CODES { message = reasons_source[index]; break }
    }
    reasons += [{code: "pending", message: message}]
  }
  if target_verdict == "confounded" {
    let blocked = blocking.join(", ")
    reasons += [{code: "confounded", message: f"the comparison is blocked by {blocked}"}]
  }
  if let chosen = row {
    var superseded: Str? = null
    if "supersededBy" in chosen { superseded = as_str(chosen.get("supersededBy")?) }
    if superseded != null {
      let pmetric = policy_map.get("metric")?.require(Str)? ?? ""
      reasons += [{code: "superseded", message: f"{pmetric} is judged as asked, but the service's cgroup reported in both windows, so {superseded ?? ""} is the better measure"}]
    }
  }
  let suppression = comparison.get("applicationSuppression") ?? null
  if as_str(policy_map.get("operation")?) != null and suppression != null {
    let item = suppression.require(Map[Any])?
    reasons += [{code: item.get("code")?.require(Str)?, message: item.get("detail")?.require(Str)?}]
  }
  if let chosen = row {
    if (chosen.get("reasonCode") ?? null) == "application-gap" {
      let coverage = comparison.get("applicationCoverage") ?? null
      if coverage != null {
        let cov = coverage.require(Map[Any])?
        let before_cov = cov.get("before")?.require(Map[Any])?
        let after_cov = cov.get("after")?.require(Map[Any])?
        let before_empty = before_cov.get("emptyBucketsWhileUp")?.require(Int)?
        let before_buckets = before_cov.get("buckets")?.require(Int)?
        let after_empty = after_cov.get("emptyBucketsWhileUp")?.require(Int)?
        let after_buckets = after_cov.get("buckets")?.require(Int)?
        reasons += [{code: "application-gap", message: f"{expected_name}: {before_empty} of {before_buckets} before and {after_empty} of {after_buckets} after five-minute buckets had no application events while the service was up"}]
      }
    }
  }
  var delivery_complete = false
  let coverage_raw = comparison.get("applicationCoverage") ?? null
  if coverage_raw != null {
    let cov = coverage_raw.require(Map[Any])?
    let before_cov = cov.get("before")?.require(Map[Any])?
    let after_cov = cov.get("after")?.require(Map[Any])?
    delivery_complete = (before_cov.get("completeness") ?? null) == "complete" and (after_cov.get("completeness") ?? null) == "complete"
  }
  if let chosen = row {
    if (chosen.get("basis") ?? null) == "observed-work" and target_verdict not in ["insufficient-data", "insufficient-coverage"] and !delivery_complete {
      var unrecorded = "producer drops"
      if coverage_raw != null {
        let cov = coverage_raw.require(Map[Any])?
        let after_cov = cov.get("after")?.require(Map[Any])?
        let rows = after_cov.get("unrecorded")?.require(List[Str])?
        if !rows.is_empty() { unrecorded = rows.join(", ") }
      }
      reasons += [{code: "observed-work", message: f"{expected_name} divides by observed work; {unrecorded} are not recorded, so completion is unproven"}]
    }
  }
  if let chosen = row {
    var detail: Str? = null
    if "reason" in chosen { detail = as_str(chosen.get("reason")?) }
    if detail != null {
      reasons += [{code: "target-unavailable", message: f"{expected_name}: {detail ?? ""}"}]
    }
  }
  if judged_verdict == "insufficient-data" {
    let source_name = policy_source(policy_map)
    let sources = comparison.get("sources")?.require(List[Map[Any]])?
    var detail = ""
    for item in sources {
      if (item.get("source") ?? null) == source_name and (item.get("status") ?? null) == "unavailable" {
        let src = item.get("source")?.require(Str)?
        let description = item.get("detail")?.require(Str)?
        detail = f": {src} unavailable, {description}"
        break
      }
    }
    reasons += [{code: "target-insufficient", message: f"{metric} has no usable value on both sides{detail}"}]
  }
  if target_verdict == "regressed" {
    let movement = if delta_percent == null { "an unbounded share" } else { display.fixed(delta_percent ?? 0.0, 1)? + "%" }
    reasons += [{code: "target-wrong-way", message: f"{metric} moved the wrong way by {movement}"}]
  }
  Ok({verdict: target_verdict, target: target, reasons: reasons})
}

proc resolve_latest(origin: Str, service: Str) -> Result[Str, Error] {
  let path = f"/api/v1/services/{service}/deployments"
  let data = remote.get_json(origin, path)?
  let history = match services.decode_history(data, service) {
    Ok(value) => value
    Err(problem) => { return Err(remote.contract_failure(path, problem.message)) }
  }
  let ordered = history.deployments |> sort-by(desc: true) .id |> sort-by .id.lower() |> sort-by(desc: true) .at_ms
  if ordered.is_empty() { return Err(remote.transport("no_deployments", f"no deployment markers are recorded for {service}")) }
  Ok(ordered[0].id)
}

## Exit category for one verification verdict.
export pure exit_for_verdict(verdict: Str) -> Int {
  match verdict {
    "improved" => 0,
    "unchanged" => 6,
    "confounded" => 6,
    "insufficient-data" => 5,
    "pending" => 5,
    "regressed" => 7,
    "insufficient-coverage" => 5,
    else => 4,
  }
}

## Run verify against one service deployment comparison.
export proc execute(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let service_name = outcome.option(context, "service") ?? ""
  let policy_map = policy.read_policy(outcome.option(context, "policy") ?? "")?
  let policy_service = policy_map.get("service")?.require(Str)?
  if policy_service != service_name {
    return Err(remote.usage(f"the policy is for service {policy_service}, not {service_name}"))
  }
  let policy_window = policy_map.get("window")?.require(Str)?
  let window_span = outcome.option(context, "window") ?? policy_window
  if window_span not in ["1h", "6h", "24h"] or window_span != policy_window {
    return Err(remote.usage(f"--window must match the policy's pre-registered window {policy_window}"))
  }
  let requested = outcome.option(context, "deployment") ?? ""
  if requested != "latest" and !rx"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$".matches(requested) {
    return Err(remote.usage("--deployment must be a deployment id or latest"))
  }
  let deployment_id = if requested == "latest" { resolve_latest(context.origin, policy_service)? } else { requested.lower() }
  let path = f"/api/v1/services/{policy_service}/deployments/{deployment_id}/comparison?window={policy_window}"
  let raw = remote.get_json(context.origin, path)?
  let comparison = match decode_comparison(raw, deployment_id, policy_window) {
    Ok(value) => value
    Err(problem) => { return Err(remote.contract_failure(path, problem.message)) }
  }
  let decision = decide_service(policy_map, comparison, context.now)?
  let verdict = decision.get("verdict")?.require(Str)?
  let operation = as_str(policy_map.get("operation")?)
  let work = as_str(policy_map.get("work")?)
  let payload: Map[Any] = {
    kind: "service-verdict",
    verdict: verdict,
    policy: {
      id: policy_map.get("id")?.require(Str)?,
      hypothesis: policy_map.get("hypothesis")?.require(Str)?,
      service: policy_service,
      metric: policy_map.get("metric")?.require(Str)?,
      operation: operation,
      work: work,
    },
    deployment: {requested: requested, id: deployment_id},
    window: policy_window,
    spec: comparison.get("spec")?,
    target: decision.get("target")?,
    producerCoverage: if let producers = comparison.get("producerCoverage")?.require(Map[Any]?) ?? null {
      {before: producers.get("before")?, after: producers.get("after")?}
    } else { null },
    sources: comparison.get("sources")?,
    reasons: decision.get("reasons")?,
    caveat: CAVEAT,
  }
  let spec = comparison.get("spec")?.require(Map[Any])?
  let before_side = spec.get("before")?.require(Map[Any])?
  let after_side = spec.get("after")?.require(Map[Any])?
  let before_from = before_side.get("fromMs")?.require(Int)?
  let before_to = before_side.get("toMs")?.require(Int)?
  let after_from = after_side.get("fromMs")?.require(Int)?
  let after_to = after_side.get("toMs")?.require(Int)?
  let version_ids: List[Str] = collect {
    for item in before_side.get("versionIds")?.require(List[Str])? { yield item }
    for item in after_side.get("versionIds")?.require(List[Str])? { yield item }
  } |> unique-by . |> collect()
  let target = decision.get("target")?.require(Map[Any])?
  let exit_code = exit_for_verdict(verdict)
  let policy_id = policy_map.get("id")?.require(Str)?
  let hypothesis = policy_map.get("hypothesis")?.require(Str)?
  var lines: List[Str] = [
    f"service verdict {verdict} (exit {exit_code}) for policy {policy_id}",
    f"hypothesis: {hypothesis}",
  ]
  let resolved = if requested == "latest" { " (resolved from latest)" } else { "" }
  lines += [f"service {policy_service}, deployment {deployment_id}{resolved}, window {policy_window}"]
  lines += [f"before [{time_text(before_from)?}, {time_text(before_to)?})"]
  lines += [f"after  [{time_text(after_from)?}, {time_text(after_to)?})"]
  var rows: List[List[Str]] = [["target", "direction", "before", "after", "delta", "percent", "verdict"]]
  let direction = policy_map.get("direction")?.require(Str)?
  let metric = policy_map.get("metric")?.require(Str)?
  rows += [[
    metric, direction, target_number(target.get("before")?)?, target_number(target.get("after")?)?,
    target_number(target.get("delta")?)?, target_number(target.get("deltaPercent")?)?, target.get("verdict")?.require(Str)?,
  ]]
  lines += services.table_lines(rows)?
  let producers_raw = comparison.get("producerCoverage") ?? null
  if producers_raw == null {
    lines += ["producer coverage: the origin could not provide it"]
  } else {
    let producers = producers_raw.require(Map[Any])?
    let before_text = coverage_text(producers.get("before")?.require(Map[Any])?)?
    let after_text = coverage_text(producers.get("after")?.require(Map[Any])?)?
    lines += [f"producer coverage before: {before_text}", f"producer coverage after: {after_text}"]
  }
  lines += ["sources:"]
  let source_rows: List[List[Str]] = collect {
    for item in comparison.get("sources")?.require(List[Map[Any]])? {
      let src = item.get("source")?.require(Str)?
      yield ["  " + src, item.get("status")?.require(Str)?, item.get("detail")?.require(Str)?]
    }
  }
  lines += services.table_lines(source_rows)?
  let reason_rows = decision.get("reasons")?.require(List[Map[Any]])?
  if !reason_rows.is_empty() {
    lines += ["reasons:"]
    for reason in reason_rows {
      let code = reason.get("code")?.require(Str)?
      let message = reason.get("message")?.require(Str)?
      lines += [f"  {code}: {message}"]
    }
  }
  lines += [f"caveat: {CAVEAT}"]
  let meta: Map[Any] = {
    project: service_name,
    windows: [{fromMs: before_from, toMs: before_to}, {fromMs: after_from, toMs: after_to}],
    measurementRevision: MEASUREMENT_REVISION,
    warnings: [{code: "resource-levels-and-work", message: CAVEAT}],
    identities: {deploymentIds: [deployment_id], versionIds: version_ids},
  }
  Ok(outcome.result(payload, lines, meta, exit_code))
}
