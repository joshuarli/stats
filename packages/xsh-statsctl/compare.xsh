##! Decode a descriptive deployment comparison without performing a request.
use display

## A response or its presentation cannot be represented by this implementation.
export error CompareError = Invalid
## Data for the existing statsctl envelope, and text lines for the caller.
export type ResultData = {payload: Map[Any], windows: List[Map[Any]], identities: Map[Any], text: List[Str]}

type Bounds = {fromMs: Int, toMs: Int}
type Side = {deploymentId: Str?, versionIds: List[Str], fromMs: Int, toMs: Int}
## Supported deployment comparison windows.
export enum Window { Hour, SixHours, Day }
enum Selection { Exact, Latest }
enum Verdict { Improved, Regressed, Unchanged, Insufficient, Confounded }
enum MetricReason { ApplicationTruncated, ApplicationUnavailable, ApplicationGap }
enum Reason { Unsettled, Disabled, NotReady, Expired, Truncated, StaleHistory, Split, BaselineMissing, BaselineSplit, Overlap, InvocationsMissing, InvocationsFloor, RouteMix, NoData }
enum Scope { HostIngest, HostHistory(Str), ProjectHistory(Str), CollectorRecord }
enum Numeric { Whole(Int), Fraction(Float) }
type Bucket = {atMs: Int, value: Numeric}
type Revision = {measurement: Numeric, observeFilter: Numeric, pricing: Str}
type Spec = {before: Side, after: Side, scope: Scope?, measurementRevision: Revision}
type Metric = {metric: Str, label: Str, unit: Str, before: Numeric?, after: Numeric?, delta: Numeric?, deltaPercent: Numeric?, verdict: Verdict, supersededBy: Str?, reason: Str?, reasonCode: MetricReason?, basis: Bool}
type Comparison = {deploymentId: Str, window: Window, before: Bounds, after: Bounds, readyAtMs: Int, beforeInvocations: Numeric?, afterInvocations: Numeric?, spec: Spec, reasons: List[Str], reasonCodes: List[Reason], deferredObjects: Bool, analyticsBefore: List[Bucket], analyticsAfter: List[Bucket], warnings: List[Str], metrics: List[Metric]}

## Parse a comparison window.
export pure window_parse(value: Str) -> Result[Window, Error] {
  match value { "1h" => Ok(.Hour), "6h" => Ok(.SixHours), "24h" => Ok(.Day), else => { fail "invalid comparison window" } }
}

## Render a comparison window for the API.
export pure window_text(value: Window) -> Str { match value { Hour => "1h", SixHours => "6h", Day => "24h" } }
pure duration(value: Window) -> Int { match value { Hour => 3600000, SixHours => 21600000, Day => 86400000 } }
pure verdict_parse(value: Str) -> Result[Verdict, Error] {
  match value { "improved" => Ok(.Improved), "regressed" => Ok(.Regressed), "unchanged" => Ok(.Unchanged), "insufficient-data" => Ok(.Insufficient), "confounded" => Ok(.Confounded), else => { fail "invalid comparison verdict" } }
}
pure verdict_text(value: Verdict) -> Str { match value { Improved => "improved", Regressed => "regressed", Unchanged => "unchanged", Insufficient => "insufficient-data", Confounded => "confounded" } }
pure metric_reason_parse(value: Str) -> Result[MetricReason, Error] {
  match value { "application-truncated" => Ok(.ApplicationTruncated), "application-unavailable" => Ok(.ApplicationUnavailable), "application-gap" => Ok(.ApplicationGap), else => { fail "invalid metric reason code" } }
}
pure metric_reason_text(value: MetricReason) -> Str { match value { ApplicationTruncated => "application-truncated", ApplicationUnavailable => "application-unavailable", ApplicationGap => "application-gap" } }
pure reason_parse(value: Str) -> Result[Reason, Error] {
  match value { "unsettled" => Ok(.Unsettled), "disabled" => Ok(.Disabled), "not-ready" => Ok(.NotReady), "expired" => Ok(.Expired), "truncated" => Ok(.Truncated), "stale-history" => Ok(.StaleHistory), "split" => Ok(.Split), "baseline-missing" => Ok(.BaselineMissing), "baseline-split" => Ok(.BaselineSplit), "overlap" => Ok(.Overlap), "invocations-missing" => Ok(.InvocationsMissing), "invocations-floor" => Ok(.InvocationsFloor), "route-mix" => Ok(.RouteMix), "no-data" => Ok(.NoData), else => { fail "invalid comparison reason code" } }
}
pure reason_text(value: Reason) -> Str {
  match value { Unsettled => "unsettled", Disabled => "disabled", NotReady => "not-ready", Expired => "expired", Truncated => "truncated", StaleHistory => "stale-history", Split => "split", BaselineMissing => "baseline-missing", BaselineSplit => "baseline-split", Overlap => "overlap", InvocationsMissing => "invocations-missing", InvocationsFloor => "invocations-floor", RouteMix => "route-mix", NoData => "no-data" }
}
pure numeric_json(value: Numeric?) -> Any {
  if let n = value { return match n { Whole(integer) => integer, Fraction(decimal) => decimal } }
  null
}

pure object(value: Any) -> Result[Map[Any], Error] {
  guard let item = value.require(Map[Any]) else { fail "invalid deployment response" }
  Ok(item)
}

pure array(value: Any, limit: Int) -> Result[List[Any], Error] {
  guard let items = value.require(List[Any]) else { fail "invalid deployment array" }
  fail "invalid deployment array" if items.len() > limit
  Ok(items)
}

pure string(value: Any, limit: Int) -> Result[Str, Error] {
  guard let text = value.require(Str) else { fail "invalid deployment string" }
  fail "invalid deployment string" if display.width(text) > limit
  Ok(text)
}

pure number(value: Any) -> Result[Numeric, Error] {
  if let Ok(integer) = value.require(Int) {
    fail "unsupported deployment precision" if integer > 9007199254740991 or integer < -9007199254740991
    return Ok(.Whole(integer))
  }
  guard let decimal = value.require(Float) else { fail "invalid deployment number" }
  fail "unsupported deployment precision" if decimal.abs() > 9007199254740991.0
  Ok(.Fraction(decimal))
}

pure nullable_number(item: Map[Any], key: Str) -> Result[Numeric?, Error] {
  fail "invalid deployment number" unless key in item
  let value = item.get(key)?
  guard value != null else { return Ok(null) }
  number(value)
}

pure timestamp(value: Any) -> Result[Int, Error] {
  let checked = number(value)?
  if let Whole(integer) = checked {
    fail "invalid deployment time" if integer < 0 or integer > 8640000000000000
    return Ok(integer)
  }
  let decimal = match checked { Fraction(n) => n, Whole(_) => { fail "invalid deployment time" } }
  fail "invalid deployment time" if decimal < 0.0 or decimal > 8640000000000000.0
  let integer = decimal.floor()?
  fail "invalid deployment time" if integer.float() != decimal
  Ok(integer)
}

pure strings(value: Any, limit: Int, width: Int) -> Result[List[Str], Error] {
  let items = array(value, limit)?
  let result: List[Str] = collect { for item in items { yield string(item, width)? } }
  Ok(result)
}

pure bounds(value: Any, span_ms: Int) -> Result[Bounds, Error] {
  let item = object(value)?
  let from = timestamp(item.get("fromMs") ?? null)?
  let to = timestamp(item.get("toMs") ?? null)?
  fail "invalid comparison duration" if to - from != span_ms
  Ok(Bounds(fromMs: from, toMs: to))
}

pure side(value: Any) -> Result[Side, Error] {
  let item = object(value)?
  fail "invalid deployment string" unless "deploymentId" in item
  let id_value = item.get("deploymentId")?
  let id = if id_value == null { null } else { string(id_value, 36)? }
  let from = timestamp(item.get("fromMs") ?? null)?
  let to = timestamp(item.get("toMs") ?? null)?
  fail "invalid comparison side" if to <= from
  Ok(Side(deploymentId: id, versionIds: strings(item.get("versionIds") ?? null, 2, 128)?, fromMs: from, toMs: to))
}

pure scope(value: Any) -> Result[Scope?, Error] {
  guard value != null else { return Ok(null) }
  let item = object(value)?
  let operation = string(item.get("operation") ?? null, 32)?
  fail "invalid comparison scope" unless "workloadClass" in item
  let raw = item.get("workloadClass")?
  match operation {
    "host.history" => Ok(.HostHistory(string(raw, 128)?))
    "project.history" => Ok(.ProjectHistory(string(raw, 128)?))
    "host.ingest" => { fail "invalid comparison scope" if raw != null; Ok(.HostIngest) }
    "collector.record" => { fail "invalid comparison scope" if raw != null; Ok(.CollectorRecord) }
    else => { fail "invalid comparison scope" }
  }
}

pure scope_json(value: Scope?) -> Any {
  if let entry = value {
    return match entry {
      HostIngest => {operation: "host.ingest", workloadClass: null}
      CollectorRecord => {operation: "collector.record", workloadClass: null}
      HostHistory(workload) => {operation: "host.history", workloadClass: workload}
      ProjectHistory(workload) => {operation: "project.history", workloadClass: workload}
    }
  }
  null
}

pure spec(value: Any) -> Result[Spec, Error] {
  let item = object(value)?
  let revision = object(item.get("measurementRevision") ?? null)?
  fail "invalid comparison scope" unless "scope" in item
  Ok(Spec(before: side(item.get("before") ?? null)?, after: side(item.get("after") ?? null)?, scope: scope(item.get("scope")?)?, measurementRevision: Revision(measurement: number(revision.get("measurement") ?? null)?, observeFilter: number(revision.get("observeFilter") ?? null)?, pricing: string(revision.get("pricing") ?? null, 32)?)))
}

pure buckets(value: Any) -> Result[List[Bucket], Error] {
  let items = array(value, 2016)?
  let result: List[Bucket] = collect {
    for raw in items {
      let item = object(raw)?
      yield Bucket(timestamp(item.get("atMs") ?? null)?, number(item.get("value") ?? null)?)
    }
  }
  Ok(result)
}

pure metric(value: Any) -> Result[Metric, Error] {
  let item = object(value)?
  let verdict = verdict_parse(string(item.get("verdict") ?? null, 1000)?)?
  let superseded = if "supersededBy" in item { string(item.get("supersededBy")?, 64)? } else { null }
  let reason = if "reason" in item { string(item.get("reason")?, 1000)? } else { null }
  let code = if "reasonCode" in item { metric_reason_parse(string(item.get("reasonCode")?, 1000)?)? } else { null }
  let basis = "basis" in item
  if basis { fail "invalid metric basis" if string(item.get("basis")?, 1000)? != "observed-work" }
  Ok(Metric(metric: string(item.get("metric") ?? null, 1000)?, label: string(item.get("label") ?? null, 1000)?, unit: string(item.get("unit") ?? null, 32)?, before: nullable_number(item, "before")?, after: nullable_number(item, "after")?, delta: nullable_number(item, "delta")?, deltaPercent: nullable_number(item, "deltaPercent")?, verdict:, supersededBy: superseded, reason:, reasonCode: code, basis:))
}

pure metric_json(item: Metric) -> Map[Any] {
  var result: Map[Any] = {metric: item.metric, label: item.label, unit: item.unit, before: numeric_json(item.before), after: numeric_json(item.after), delta: numeric_json(item.delta), deltaPercent: numeric_json(item.deltaPercent), verdict: verdict_text(item.verdict)}
  if let value = item.supersededBy { result = result.set("supersededBy", value) }
  if let value = item.reason { result = result.set("reason", value) }
  if let value = item.reasonCode { result = result.set("reasonCode", metric_reason_text(value)) }
  if item.basis { result = result.set("basis", "observed-work") }
  result
}

pure decode(data: Any, deployment_id: Str, window: Window) -> Result[Comparison, Error] {
  let item = object(data)?
  fail "deployment comparison mismatch" if (item.get("deploymentId") ?? null) != deployment_id or (item.get("window") ?? null) != window_text(window)
  let raw_metrics = array(item.get("metrics") ?? null, 96)?
  let metrics: List[Metric] = collect { for value in raw_metrics { yield metric(value)? } }
  let reasons = strings(item.get("reasons") ?? null, 20, 1000)?
  let raw_codes = strings(item.get("reasonCodes") ?? null, 20, 32)?
  let codes: List[Reason] = collect { for code in raw_codes { yield reason_parse(code)? } }
  guard let deferred = (item.get("deferredObjects") ?? null).require(Bool) else { fail "invalid deployment boolean" }
  let analytics = object(item.get("analyticsInvocations") ?? null)?
  Ok(Comparison(deploymentId: deployment_id, window:, before: bounds(item.get("before") ?? null, duration(window))?, after: bounds(item.get("after") ?? null, duration(window))?, readyAtMs: timestamp(item.get("readyAtMs") ?? null)?, beforeInvocations: nullable_number(item, "beforeInvocations")?, afterInvocations: nullable_number(item, "afterInvocations")?, spec: spec(item.get("spec") ?? null)?, reasons:, reasonCodes: codes, deferredObjects: deferred, analyticsBefore: buckets(analytics.get("before") ?? null)?, analyticsAfter: buckets(analytics.get("after") ?? null)?, warnings: strings(item.get("warnings") ?? null, 20, 1000)?, metrics:))
}

pure comparison_json(item: Comparison) -> Map[Any] {
  let revision = item.spec.measurementRevision
  let spec_data = {before: item.spec.before, after: item.spec.after, scope: scope_json(item.spec.scope), measurementRevision: {measurement: numeric_json(revision.measurement), observeFilter: numeric_json(revision.observeFilter), pricing: revision.pricing}}
  let before: List[Map[Any]] = [{atMs: bucket.atMs, value: numeric_json(bucket.value)} for bucket in item.analyticsBefore]
  let after: List[Map[Any]] = [{atMs: bucket.atMs, value: numeric_json(bucket.value)} for bucket in item.analyticsAfter]
  {deploymentId: item.deploymentId, window: window_text(item.window), before: item.before, after: item.after, readyAtMs: item.readyAtMs, beforeInvocations: numeric_json(item.beforeInvocations), afterInvocations: numeric_json(item.afterInvocations), spec: spec_data, reasons: item.reasons, reasonCodes: [reason_text(code) for code in item.reasonCodes], deferredObjects: item.deferredObjects, analyticsInvocations: {before: before, after: after}, warnings: item.warnings, metrics: [metric_json(row) for row in item.metrics]}
}

# Reject values near a rounding tie, where binary scaling cannot establish the
# same direction as JavaScript's toFixed on the original double.
proc number_text(value: Numeric?) -> Result[Str, Error] {
  guard value != null else { return Ok("unavailable") }
  let decimal = match value { Whole(integer) => { return Ok(f"{integer}") }, Fraction(number_value) => number_value }
  fail "unsupported comparison text precision" if decimal.abs() >= 100000000.0
  let scaled = decimal.abs() * 10000.0
  let fraction = scaled - scaled.floor()?.float()
  fail "unsupported comparison text precision" if (fraction - 0.5).abs() < 0.001
  var text = decimal.format(precision: 4)
  while text.ends_with("0") { text = text[..text.count_chars() - 1] }
  if text.ends_with(".") { text = text[..text.count_chars() - 1] }
  return Ok("0") when text == "-0"
  Ok(text)
}

proc time_text(value: Int) -> Result[Str, Error] {
  let rendered = display.timestamp(value)?
  if rendered.starts_with("+") and rendered.split("-")[0].byte_len() == 6 { return Ok("+0" + rendered[1..]) }
  Ok(rendered)
}

proc table(rows: List[List[Str]]) -> Result[List[Str], Error] {
  var widths = [0 for _ in rows[0]]
  for row in rows { for i in range(row.len()) { if display.width(row[i]) > widths[i] { widths[i] = display.width(row[i]) } } }
  let lines: List[Str] = collect {
    for row in rows {
      var line = ""
      for i in range(row.len() - 1) { line += row[i] + " ".repeat(widths[i] + 2 - display.width(row[i]))? }
      yield line + row[-1]
    }
  }
  Ok(lines)
}

proc build(data: Any, requested: Str, deployment_id: Str, window: Str, version_ids: List[Str]) -> Result[ResultData, Error] {
  let uuid = rx"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
  fail "invalid resolved deployment id" unless uuid.matches(deployment_id)
  let selection: Selection = if requested == "latest" { .Latest } else { .Exact }
  if selection is Exact {
    fail "invalid requested deployment id" if requested != deployment_id or !version_ids.is_empty()
  } else {
    fail "invalid resolved deployment metadata" if deployment_id != deployment_id.lower() or version_ids.is_empty() or version_ids.len() > 2
    for id in version_ids { fail "invalid resolved version id" unless uuid.matches(id) and id == id.lower() }
    fail "duplicate resolved version id" if version_ids.len() == 2 and version_ids[0] == version_ids[1]
  }
  let comparison = decode(data, deployment_id, window_parse(window)?)?
  let {before, after, ..} = comparison
  let suffix = match selection { Latest => " (resolved from latest)", Exact => "" }
  let before_invocations = number_text(comparison.beforeInvocations)?
  let after_invocations = number_text(comparison.afterInvocations)?
  let ready = time_text(comparison.readyAtMs)?
  var lines = ["descriptive comparison, not acceptance; run `statsctl verify` for a verdict", f"deployment {deployment_id}{suffix}, window {window}", f"before [{time_text(before.fromMs)?}, {time_text(before.toMs)?}), invocations {before_invocations}", f"after  [{time_text(after.fromMs)?}, {time_text(after.toMs)?}), invocations {after_invocations}", f"ready at {ready}"]
  if !comparison.reasons.is_empty() { lines += ["reasons the comparison is withheld:"]; lines += ["  " + reason for reason in comparison.reasons] }
  if !comparison.warnings.is_empty() { lines += ["warnings:"]; lines += ["  " + warning for warning in comparison.warnings] }
  if !comparison.metrics.is_empty() {
    var rows = [["metric", "unit", "before", "after", "delta", "percent", "verdict"]]
    for item in comparison.metrics {
      rows += [[item.label, item.unit, number_text(item.before)?, number_text(item.after)?, number_text(item.delta)?, number_text(item.deltaPercent)?, verdict_text(item.verdict)]]
    }
    lines += table(rows)?
  }
  let windows: List[Map[Any]] = [{fromMs: before.fromMs, toMs: before.toMs}, {fromMs: after.fromMs, toMs: after.toMs}]
  Ok(ResultData(payload: {kind: "descriptive", requested: requested, resolvedDeploymentId: deployment_id, comparison: comparison_json(comparison)}, windows:, identities: {deploymentIds: [deployment_id], versionIds: version_ids}, text: lines))
}

## Validate the server response and construct the envelope fields and text.
## The caller resolves latest and supplies its sorted version IDs before invoking this function.
## Exact IDs require no version IDs. Both machine and text callers receive the
## same fail-closed result: integers outside the safe range, display numbers
## close to rounding ties, or floating displays at magnitude >= 100000000, fail.
## No I/O, envelope timestamp, project or transport behavior is supplied here.
export proc render(data: Any, requested: Str, deployment_id: Str, window: Str, version_ids: List[Str]) -> Result[ResultData, Error] {
  build(data, requested, deployment_id, window, version_ids) ?? { return Err(CompareError.Invalid(.message), cause: .) }
}
