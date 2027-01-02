##! Offline rollout finding calculation and presentation; no transport or dispatch.
use display

## Default minimum and maximum rollout age.
export const DEFAULT_WINDOW = {settle: "3h", within: "24h"}

## Observed services accepted by the reference rollout command.
export pure observed_services() -> List[Str] {
  ["stats", "usr-memories", "nanoshop-storied", "nanoshop-fieldhouse", "nanoshop-tidewater", "discover", "discover-preview"]
}

## A validated rollout age window.
export type Window = {settle: Str, within: Str, startedFromMs: Int, startedToMs: Int}
## Count supplied by the caller after selecting due deployments.
export type Checked = {service: Str, rollouts: Int}
## A finding suitable for the statsctl/1 payload.
export type Finding = {rolloutId: Str, service: Str, atMs: Int, versions: List[VersionLabel], changes: List[Change], drillIn: List[Str]}
## An expired report is not a finding; the caller emits the expiry warning.
export type ImpactResult = {expired: Bool, finding: Finding?}
## The payload and envelope fields; the caller owns warnings and the envelope.
export type ResultData = {payload: Map[Any], windows: List[Map[Any]], identities: Map[Any], text: List[Str], exit: Int}

## A version label in the output.
export type VersionLabel = {id: Str, label: Str?}
## The source stage for a route measurement.
export enum Stage: Str { Worker = "worker", Object = "object" }
## Issue change category.
export enum IssueKind: Str { NewIssue = "new-issue", Regression = "regression" }
## A changed issue.
export type IssueChange = {kind: IssueKind, fingerprint: Str, name: Str, operation: Str?, frame: Str?, occurrences: Int}
## Failure-rate side of a comparison.
export type RateSide = {requests: Int, failed: Int, rate: Float}
## A significant failure-rate comparison.
export type RateChange = {before: RateSide, after: RateSide, change: Float, twoStdErr: Float}
## A significant CPU comparison.
export type CpuChange = {stage: Stage, route: Str, beforeMs: Float, afterMs: Float, changeMs: Float, twoStdErrMs: Float, beforeRequests: Int, afterRequests: Int}
## A finding change, one of the Node output shapes.
export enum Change { Issue(IssueChange), Rate(RateChange), Cpu(CpuChange) }
enum ImpactState: Str { Measured = "measured", Expired = "expired" }
type Version = {version: Str, label: Str?, introduced: Bool, requests: Int, failed: Int}
type RouteVersion = {version: Str, requests: Int, mean: Float?, stderr: Float?}
type Route = {stage: Stage, label: Str, versions: List[RouteVersion]}
type Side = {requests: Int, mean: Float, stderr: Float?}

pure duration(value: Str) -> Result[Int, Error] {
  fail "invalid rollout duration" unless rx"^[1-9][0-9]{0,3}[mhd]$".matches(value)
  let amount = value[..value.byte_len() - 1] as Int
  let factor = match value[value.byte_len() - 1..] { "m" => 60000, "h" => 3600000, else => 86400000 }
  Ok(amount * factor)
}

## Parse the two caller-provided spans and bind them to one clock reading.
export pure window(settle: Str, within_value: Str, now: Int) -> Result[Window, Error] {
  let a = duration(settle)?
  let b = duration(within_value)?
  fail "settle must be shorter than within" if a >= b
  fail "invalid clock" if now < 0 or now > 8640000000000000
  Ok(Window(settle:, within: within_value, startedFromMs: now - b, startedToMs: now - a))
}

## Select the inclusive age window and order ties by deployment ID.
## The caller supplies a validated deployment history.
export pure due(entries: List[Map[Any]], window: Window) -> Result[List[Map[Any]], Error] {
  let selected = [item for item in entries if item.get("atMs")?.require(Int)? >= window.startedFromMs and item.get("atMs")?.require(Int)? <= window.startedToMs]
  Ok(selected |> sort-by .get("id")?.require(Str)? |> sort-by .get("atMs")?.require(Int)? |> collect())
}

pure obj(value: Any) -> Result[Map[Any], Error] { value.require() }
pure list(value: Any, limit: Int) -> Result[List[Any], Error] {
  let items = value.require(List[Any])?
  fail "rollout array too long" if items.len() > limit
  Ok(items)
}
pure text(value: Any, limit: Int) -> Result[Str, Error] {
  let result = value.require(Str)?
  fail "rollout string too long" if display.width(result) > limit
  Ok(result)
}
pure optional_text(row: Map[Any], key: Str, limit: Int) -> Result[Str?, Error] {
  let value = row.get(key)?
  return Ok(null) when value == null
  Ok(text(value, limit)?)
}
pure integer(value: Any, maximum: Int) -> Result[Int, Error] {
  let n = if let Ok(i) = value.require(Int) { i } else {
    let f = value.require(Float)?
    fail "invalid rollout integer" if f < 0.0 or f > maximum.float() or f - f != 0.0
    let i = f.floor()?
    fail "invalid rollout integer" if i.float() != f
    i
  }
  fail "invalid rollout integer" if n < 0 or n > maximum
  Ok(n)
}
pure measure(row: Map[Any], key: Str) -> Result[Float?, Error] {
  let value = row.get(key)?
  return Ok(null) when value == null
  let n = if let Ok(i) = value.require(Int) { i.float() } else { value.require(Float)? }
  # Bound intermediate weighted sums and reject non-finite data.
  fail "unsupported rollout measure" if n < 0.0 or n > 1000000000000.0 or n - n != 0.0
  Ok(n)
}
pure version(raw: Any) -> Result[Version, Error] {
  let row = obj(raw)?
  let requests = integer(row.get("requests")?, 1000000000000)?
  let failed = integer(row.get("failed")?, 1000000000000)?
  fail "failed exceeds requests" if failed > requests
  Ok(Version(version: text(row.get("version")?, 64)?, label: optional_text(row, "label", 128)?, introduced: row.get("introduced")?.require()?, requests:, failed:))
}
pure parse_route(raw: Any) -> Result[Route, Error] {
  let row = obj(raw)?
  let stage = row.get("stage")?.require(Stage)?
  let versions: List[RouteVersion] = collect {
    for value in list(row.get("versions")?, 8)? {
      let item = obj(value)?
      # Validate even fields not used by the calculation.
      for key in ["p50CpuMs", "p95CpuMs", "p50WallMs", "p95WallMs"] { let _ = measure(item, key)? }
      yield RouteVersion(version: text(item.get("version")?, 64)?, requests: integer(item.get("requests")?, 1000000000000)?, mean: measure(item, "cpuMeanMs")?, stderr: measure(item, "cpuStdErrMs")?)
    }
  }
  Ok(Route(stage:, label: text(row.get("label")?, 128)?, versions:))
}
pure issues(raw: Any, kind: IssueKind) -> Result[List[Change], Error] {
  let result: List[Change] = collect {
    for value in list(raw, 50)? {
      let row = obj(value)?
      let _ = integer(row.get("firstAtMs")?, 9007199254740991)?
      yield .Issue(IssueChange(kind:, fingerprint: text(row.get("fingerprint")?, 64)?, name: text(row.get("name")?, 128)?, operation: optional_text(row, "operation", 64)?, frame: optional_text(row, "frame", 1024)?, occurrences: integer(row.get("occurrences")?, 9007199254740991)?))
    }
  }
  Ok(result)
}
pure side(route: Route, introduced: List[Str], after: Bool) -> Side? {
  var requests = 0
  var total = 0.0
  var variance = 0.0
  var complete = true
  for item in route.versions {
    if item.version in introduced != after or item.requests == 0 or item.mean == null { continue }
    requests += item.requests
    total += item.requests.float() * item.mean
    if let error = item.stderr { let term = item.requests.float() * error; variance += term * term } else { complete = false }
  }
  return null when requests == 0
  let stderr = if complete { (variance / (requests.float() * requests.float())).sqrt() } else { null }
  Side(requests:, mean: total / requests.float(), stderr:)
}
pure changes(versions: List[Version], routes: List[Route], introduced: List[Str], new_issues: List[Change], regressions: List[Change]) -> List[Change] {
  var result = new_issues + regressions
  var before_requests = 0
  var after_requests = 0
  var before_failed = 0
  var after_failed = 0
  for item in versions {
    if item.introduced { after_requests += item.requests; after_failed += item.failed } else { before_requests += item.requests; before_failed += item.failed }
  }
  if before_requests > 0 and after_requests > 0 {
    let before = before_failed.float() / before_requests.float()
    let after = after_failed.float() / after_requests.float()
    let spread = 2.0 * (before * (1.0 - before) / before_requests.float() + after * (1.0 - after) / after_requests.float()).sqrt()
    let change = after - before
    if change.abs() > spread {
      result += [.Rate(RateChange(before: RateSide(requests: before_requests, failed: before_failed, rate: before), after: RateSide(requests: after_requests, failed: after_failed, rate: after), change:, twoStdErr: spread))]
    }
  }
  for item in routes {
    let before = side(item, introduced, false)
    let after = side(item, introduced, true)
    if before == null or after == null or before.stderr == null or after.stderr == null { continue }
    let spread = 2.0 * (before.stderr * before.stderr + after.stderr * after.stderr).sqrt()
    let change = after.mean - before.mean
    if change.abs() > spread {
      result += [.Cpu(CpuChange(stage: item.stage, route: item.label, beforeMs: before.mean, afterMs: after.mean, changeMs: change, twoStdErrMs: spread, beforeRequests: before.requests, afterRequests: after.requests))]
    }
  }
  result
}

## Validate an impact response and calculate its finding, or mark it expired.
## Request counts and nonnegative measurements are bounded to 10^12; invalid
## failure counts and out-of-range timestamps fail closed, including in JSON.
export pure finding(data: Any, service: Str, rollout_id: Str) -> Result[ImpactResult, Error] {
  fail "invalid service" unless rx"^[a-z0-9][a-z0-9-]{0,63}$".matches(service)
  fail "invalid rollout id" unless rx"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$".matches(rollout_id)
  let row = obj(data)?
  fail "rollout id mismatch" if text(row.get("rolloutId")?, 64)? != rollout_id
  let at = integer(row.get("atMs")?, 8640000000000000)?
  let _ = optional_text(row, "previousRolloutId", 64)?
  let _ = integer(row.get("baselineMs")?, 9007199254740991)?
  let state = row.get("state")?.require(ImpactState)?
  let introduced: List[Str] = collect { for value in list(row.get("introduced")?, 4)? { yield text(value, 64)? } }
  for id in introduced { fail "unsafe version id" unless rx"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$".matches(id) }
  let new_issues = issues(row.get("newIssues")?, .NewIssue)?
  let regressions = issues(row.get("regressions")?, .Regression)?
  let versions: List[Version] = collect { for value in list(row.get("versions")?, 8)? { yield version(value)? } }
  let routes: List[Route] = collect { for value in list(row.get("routes")?, 20)? { yield parse_route(value)? } }
  if "sampling" in row {
    let sample = obj(row.get("sampling")?)?
    let keep = integer(sample.get("keepPerMillion")?, 1000000)?
    let _ = keep
    let _ = integer(sample.get("kept")?, 9007199254740991)?
    let _ = integer(sample.get("observed")?, 9007199254740991)?
  }
  return Ok(ImpactResult(true, null)) when state == .Expired
  let calculated = changes(versions, routes, introduced, new_issues, regressions)
  return Ok(ImpactResult(false, null)) when calculated.is_empty()
  let labels: List[VersionLabel] = [VersionLabel(id: item.version, label: item.label) for item in versions if item.introduced]
  var drill = [f"statsctl observe deployment --project {service} --deployment {rollout_id} --json"]
  drill += [f"statsctl observe issues --project {service} --introduced-in {id} --json" for id in introduced]
  Ok(ImpactResult(false, Finding(rolloutId: rollout_id, service:, atMs: at, versions: labels, changes: calculated, drillIn: drill)))
}

pure fixed(n: Float) -> Result[Str, Error] { display.fixed(n, 2) }
pure signed(n: Float) -> Result[Str, Error] { Ok((if n >= 0.0 { "+" } else { "" }) + fixed(n)?) }
pure change_wire(change: Change) -> Map[Any] {
  match change {
    Issue(value) => {kind: value.kind, fingerprint: value.fingerprint, name: value.name, operation: value.operation, frame: value.frame, occurrences: value.occurrences}
    Rate(value) => {kind: "failure-rate", before: value.before, after: value.after, change: value.change, twoStdErr: value.twoStdErr}
    Cpu(value) => {kind: "cpu", stage: value.stage, route: value.route, beforeMs: value.beforeMs, afterMs: value.afterMs, changeMs: value.changeMs, twoStdErrMs: value.twoStdErrMs, beforeRequests: value.beforeRequests, afterRequests: value.afterRequests}
  }
}
pure change_text(change: Change) -> Result[Str, Error] {
  match change {
    Issue(value) => {
      let label = if value.kind == .NewIssue { "new issue" } else { "regression" }
      let op_text = if let op = value.operation { f" [{op}]" } else { "" }
      let frame_text = if let frame = value.frame { f" {frame}" } else { "" }
      Ok(f"{label}: {value.name}{op_text}{frame_text} ({value.occurrences} occurrences)")
    }
    Cpu(value) => {
      let before = fixed(value.beforeMs)?
      let after = fixed(value.afterMs)?
      let diff = signed(value.changeMs)?
      let spread = fixed(value.twoStdErrMs)?
      Ok(f"cpu {value.stage} {value.route}: {before} -> {after} ms ({diff}, spread +-{spread}; {value.beforeRequests} -> {value.afterRequests} calls)")
    }
    Rate(value) => {
      let b = fixed(value.before.rate * 100.0)?
      let a = fixed(value.after.rate * 100.0)?
      let diff = signed(value.change * 100.0)?
      let spread = fixed(value.twoStdErr * 100.0)?
      Ok(f"failure rate: {b}% of {value.before.requests} -> {a}% of {value.after.requests} ({diff} points, spread +-{spread})")
    }
  }
}
proc time_text(ms: Int) -> Result[Str, Error] {
  let rendered = display.timestamp(ms)?
  if rendered.starts_with("+") and rendered.split("-")[0].byte_len() == 6 { return Ok("+0" + rendered[1..]) }
  Ok(rendered)
}

## Assemble payload, identities and text from caller-ordered, already checked impacts.
## IDs include all successfully read impacts, including expired and quiet ones.
## Inputs are capped at 1000 checked services, findings and impact IDs per call.
export proc render(window: Window, checked: List[Checked], findings: List[Finding], rollout_ids: List[Str]) -> Result[ResultData, Error] {
  fail "too many rollout results" if checked.len() > 1000 or findings.len() > 1000 or rollout_ids.len() > 1000
  var total = 0
  for item in checked {
    fail "invalid checked service" unless rx"^[a-z0-9][a-z0-9-]{0,63}$".matches(item.service)
    fail "invalid checked count" if item.rollouts < 0 or item.rollouts > 1000
    total += item.rollouts
  }
  for id in rollout_ids { fail "invalid rollout id" unless rx"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$".matches(id) }
  var ids = []
  for item in findings {
    fail "invalid finding service" unless rx"^[a-z0-9][a-z0-9-]{0,63}$".matches(item.service)
    fail "invalid finding id" unless rx"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$".matches(item.rolloutId)
    fail "invalid finding size" if item.atMs < 0 or item.atMs > 8640000000000000 or item.versions.len() > 8 or item.changes.len() > 121 or item.drillIn.len() > 5
    for command in item.drillIn { fail "invalid drill in" if display.width(command) > 512 }
    for entry in item.versions {
      let id = entry.id
      fail "rollout string too long" if display.width(id) > 64
      if id not in ids { ids += [id] }
    }
  }
  var lines = [f"observe rollouts started [{time_text(window.startedFromMs)?}, {time_text(window.startedToMs)?}) (within {window.within}, settled {window.settle}): {total} checked, {findings.len()} with findings"]
  if findings.is_empty() { lines += ["nothing to report"] }
  for item in findings {
    let labels: List[Str] = collect { for v in item.versions { yield v.label ?? v.id } }
    let versions = labels.join(", ")
    let suffix = if versions == "" { "" } else { f" ({versions})" }
    lines += ["", f"{item.service} rollout {item.rolloutId} at {time_text(item.atMs)?}{suffix}"]
    for change in item.changes |> take(50) { lines += ["  " + change_text(change)?] }
    if item.changes.len() > 50 { let omitted = item.changes.len() - 50; lines += [f"  {omitted} more changes omitted; use --json"] }
    for command in item.drillIn { lines += ["  drill in  " + command] }
  }
  let wire_findings: List[Map[Any]] = [{rolloutId: item.rolloutId, service: item.service, atMs: item.atMs, versions: item.versions, changes: [change_wire(change) for change in item.changes], drillIn: item.drillIn} for item in findings]
  Ok(ResultData(payload: {settle: window.settle, within: window.within, startedFromMs: window.startedFromMs, startedToMs: window.startedToMs, checked: checked, findings: wire_findings}, windows: [{fromMs: window.startedFromMs, toMs: window.startedToMs}], identities: {deploymentIds: rollout_ids, versionIds: ids}, text: lines, exit: if findings.is_empty() { 0 } else { 8 }))
}
