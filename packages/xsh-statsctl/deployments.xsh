##! Validate and list deployment history from the Stats API.
use display

## A deployment response did not satisfy the telemetry contract.
export error DeploymentError = Invalid

## One allocated version and its percentage.
export type Version = {id: Str, percentage: Float}
## One recorded deployment.
export type Deployment = {id: Str, atMs: Int, source: Str, message: Str?, deferred: Bool, versions: List[Version]}
## Deployment synchronization attempt.
export type Sync = {lastAttemptAtMs: Int, lastSuccessAtMs: Int?, error: Str?, truncated: Bool}
## Synchronization fields shown in the command payload.
export type SyncPayload = {lastAttemptAtMs: Int, lastSuccessAtMs: Int?, ageMs: Int?, error: Str?, truncated: Bool}
## Validated deployment history.
export type History = {worker: Str, enabled: Bool, sync: Sync?, deployments: List[Deployment]}
type Bounds = {fromMs: Int, toMs: Int}
type Comparable = {window: Str, before: Bounds, after: Bounds, overlaps: List[Str], baselineKnown: Bool, clean: Bool}
type Listed = {id: Str, atMs: Int, source: Str, message: Str?, deferred: Bool, versions: List[Version], comparable: List[Comparable]}
## The decoded output and metadata for the statsctl envelope.
export type ResultData = {payload: Map[Any], warnings: List[Map[Any]], identities: Map[Any]}

pure uuid(value: Str) -> Result[Str, Error] {
  fail "invalid deployment id" unless rx"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$".matches(value)
  Ok(value.lower())
}

pure text(value: Str, limit: Int) -> Result[Str, Error] {
  fail "invalid deployment text" if display.width(value) > limit
  for byte in bytes.from_text(value) { fail "invalid deployment text" if byte < 32 or byte == 127 }
  Ok(value)
}

pure annotation(value: Str?, limit: Int) -> Result[Str?, Error] {
  guard value != null else { return Ok(null) }
  fail "invalid deployment annotation" if display.width(value) > limit
  var output = ""
  for char in value {
    let first = bytes.from_text(char).byte_at(0) ?? 0
    output += if first < 32 or first == 127 { " " } else { char }
  }
  Ok(output)
}

pure number(value: Any) -> Result[Float, Error] {
  if let Ok(integer) = value.require(Int) { return Ok(integer.float()) }
  guard let decimal = value.require(Float) else { fail "invalid deployment number" }
  Ok(decimal)
}

pure object(value: Any) -> Result[Map[Any], Error] {
  guard let result = value.require(Map[Any]) else { fail "invalid deployment response" }
  Ok(result)
}

pure array(value: Any, limit: Int) -> Result[List[Any], Error] {
  guard let result = value.require(List[Any]) else { fail "invalid deployment array" }
  fail "invalid deployment array" if result.len() > limit
  Ok(result)
}

pure string(value: Any, limit: Int) -> Result[Str, Error] {
  guard let result = value.require(Str) else { fail "invalid deployment string" }
  fail "invalid deployment string" if display.width(result) > limit
  Ok(result)
}

pure boolean(value: Any) -> Result[Bool, Error] {
  guard let result = value.require(Bool) else { fail "invalid deployment boolean" }
  Ok(result)
}

pure annotation_value(value: Any, limit: Int) -> Result[Str?, Error] {
  guard let annotation_text = value.require(Str?) else { fail "invalid deployment annotation" }
  annotation(annotation_text, limit)
}

pure uuid_value(value: Any) -> Result[Str, Error] {
  guard let id = value.require(Str) else { fail "invalid deployment text" }
  uuid(id)
}

pure timestamp(value: Any) -> Result[Int, Error] {
  let n = number(value)?
  fail "invalid deployment time" if n < 0.0 or n > 8640000000000000.0
  let integer = n.floor()?
  fail "invalid deployment time" if integer.float() != n
  Ok(integer)
}

## Validate deployment history without computing presentation metadata.
export pure decode_history(data: Any, project: Str) -> Result[History, Error] {
  let root = object(data)?
  let found = (root.get("projectId") ?? null).require(Str)
  fail "deployment project mismatch" if found is Err(_) or found? != project
  let raw = array(root.get("deployments") ?? null, 1000)?
  var deployments: List[Deployment] = []
  for value in raw {
    let item = object(value)?
    let at = timestamp(item.get("atMs") ?? null)?
    let deferred = boolean(item.get("deferred") ?? null)?
    let raw_versions = array(item.get("versions") ?? null, 2)?
    fail "invalid deployment versions" if raw_versions.is_empty()
    var versions: List[Version] = []
    var version_ids = []
    var sum = 0.0
    for version_value in raw_versions {
      let entry = object(version_value)?
      guard let percentage = number(entry.get("percentage") ?? null) else { fail "invalid deployment percentage" }
      fail "invalid deployment percentage" if percentage <= 0.0 or percentage > 100.0
      let version_id = uuid_value(entry.get("id") ?? null)?
      fail "invalid deployment allocation" if version_id in version_ids
      version_ids += [version_id]
      sum += percentage
      versions += [Version(version_id, percentage)]
    }
    fail "invalid deployment allocation" if (sum - 100.0).abs() > 0.000001
    let id = uuid_value(item.get("id") ?? null)?
    guard let source_raw = (item.get("source") ?? null).require(Str) else { fail "invalid deployment text" }
    let source = text(source_raw, 128)?
    let message = annotation_value(item.get("message") ?? null, 1000)?
    deployments += [Deployment(id:, atMs: at, source:, message:, deferred:, versions: versions |> sort-by .id)]
  }
  var seen = []
  for item in deployments { fail "duplicate deployment" if item.id in seen; seen += [item.id] }
  let metadata = array(root.get("versions") ?? null, 2000)?
  for value in metadata {
    let entry = object(value)?
    let id = string(entry.get("id") ?? null, 36)?
    fail "version identity mismatch" if uuid(id)? != id
    let _ = annotation_value(entry.get("tag") ?? null, 100)?
    let _ = annotation_value(entry.get("message") ?? null, 1000)?
  }
  let sync_value = root.get("sync") ?? null
  fail "invalid deployment response" unless "sync" in root
  var sync: Sync? = null
  if sync_value != null {
    let item = object(sync_value)?
    let attempted = timestamp(item.get("lastAttemptAtMs") ?? null)?
    fail "invalid deployment number" unless "lastSuccessAtMs" in item
    let last = item.get("lastSuccessAtMs")?
    let success = if last == null { null } else { timestamp(last)? }
    fail "invalid deployment string" unless "error" in item
    let raw_error = item.get("error")?
    let error = if raw_error == null { null } else { string(raw_error, 128)? }
    sync = Sync(lastAttemptAtMs: attempted, lastSuccessAtMs: success, error:, truncated: boolean(item.get("truncated") ?? null)?)
  }
  let worker = string(root.get("worker") ?? null, 63)?
  let enabled = boolean(root.get("enabled") ?? null)?
  Ok(History(worker, enabled, sync, deployments))
}

pure comparable(item: Deployment, all: List[Deployment], ordered: List[Deployment], window: Str, duration: Int) -> Comparable {
  let before_end = item.atMs / 300000 * 300000
  let after_start = (item.atMs + 299999) / 300000 * 300000 + 300000
  let before = Bounds(fromMs: before_end - duration, toMs: before_end)
  let after = Bounds(fromMs: after_start, toMs: after_start + duration)
  var previous: Deployment? = null
  for candidate in all {
    if candidate.atMs < item.atMs and (previous == null or candidate.atMs > previous.atMs) { previous = candidate }
  }
  let baseline = previous != null and previous.atMs <= before.fromMs
  var overlaps = [
    candidate.id
    for candidate in ordered
    if candidate.id != item.id and candidate.atMs >= before.fromMs and candidate.atMs < after.toMs
    if previous == null or previous.atMs != before.fromMs or candidate.id != previous.id
  ]
  Comparable(window:, before:, after:, overlaps:, baselineKnown: baseline, clean: baseline and overlaps.is_empty())
}

proc time_text(value: Int?) -> Result[Str, Error] {
  let result = display.timestamp(value)?
  if result.starts_with("+") and result.split("-")[0].byte_len() == 6 { return Ok("+0" + result[1..]) }
  Ok(result)
}

pure percentage_text(value: Float) -> Str {
  let digits = f"{value}"
  return digits when value >= 0.000001
  var first = 2
  while digits[first..first + 1] == "0" { first += 1 }
  let exponent = first - 1
  return f"{digits[first..]}e-{exponent}" when first + 1 == digits.byte_len()
  f"{digits[first..first + 1]}.{digits[first + 1..]}e-{exponent}"
}

## Validate and render deployment history.
export proc render(data: Any, project: Str, machine: Bool, now: Int) -> Result[ResultData, Error] {
  let history = decode_history(data, project) ?? { return Err(DeploymentError.Invalid(.message), cause: .) }
  let all = history.deployments |> sort-by .id |> sort-by(desc: true) .atMs
  var listed: List[Listed] = []
  var version_ids = []
  for item in all {
    let comparisons = [comparable(item, history.deployments, all, "1h", 3600000), comparable(item, history.deployments, all, "6h", 21600000), comparable(item, history.deployments, all, "24h", 86400000)]
    listed += [Listed(...item, comparable: comparisons)]
    for version in item.versions { if version.id not in version_ids { version_ids += [version.id] } }
  }
  let warnings: List[Map[Any]] = collect {
    if !history.enabled { yield {code: "deployments_not_enabled", message: "deployment history is not enabled for this project"} }
    if history.sync != null and history.sync.truncated { yield {code: "history_truncated", message: "the deployment list was truncated, so older deployments are missing"} }
    if history.sync != null and history.sync.error != null { yield {code: "sync_error", message: history.sync.error} }
  }
  var sync: SyncPayload? = null
  if history.sync != null {
    let source = history.sync
    var age: Int? = null
    if source.lastSuccessAtMs != null { age = if now > source.lastSuccessAtMs { now - source.lastSuccessAtMs } else { 0 } }
    sync = SyncPayload(lastAttemptAtMs: source.lastAttemptAtMs, lastSuccessAtMs: source.lastSuccessAtMs, ageMs: age, truncated: source.truncated, error: source.error)
  }
  if !machine {
    let enabled = if history.enabled { "enabled" } else { "not enabled" }
    print f"deployments for {project} ({history.worker}), deployment history {enabled}"
    if history.sync == null { print "sync: never attempted" } else {
      let source = history.sync
      let last = time_text(source.lastSuccessAtMs)?
      let age = if source.lastSuccessAtMs == null { "" } else { f" ({((if now > source.lastSuccessAtMs { now - source.lastSuccessAtMs } else { 0 }) + 30000) / 60000} min ago)" }
      let truncated = if source.truncated { "yes" } else { "no" }
      let error = source.error ?? "none"
      print f"sync: last success {last}{age}, truncated {truncated}, error {error}"
    }
    if listed.is_empty() { print "no deployments recorded" } else {
      var rows = [["deployment", "time", "source", "deferred", "versions", "1h", "6h", "24h"]]
      for item in listed |> take(50) {
        let versions = [f"{v.id}:{percentage_text(v.percentage)}%" for v in item.versions].join(" ")
        let cells = [if !c.overlaps.is_empty() { f"overlap({c.overlaps.len()})" } else if c.baselineKnown { "clean" } else { "no-baseline" } for c in item.comparable]
        rows += [[item.id, time_text(item.atMs)?, item.source, if item.deferred { "yes" } else { "no" }, versions, @cells]]
      }
      display.table(rows)
      if listed.len() > 50 { let omitted = listed.len() - 50; print f"{omitted} older deployments omitted; use --json for all" }
      print "clean: no other deployment in the before or after window, and a known baseline. Compare with `statsctl compare`; accept with `statsctl verify`."
    }
  }
  let serialized: List[Map[Any]] = collect {
    for item in listed {
      let versions: List[Map[Any]] = collect {
        for version in item.versions {
          var entry: Map[Any] = {id: version.id, percentage: version.percentage}
          let integral = version.percentage.floor()?
          if integral.float() == version.percentage { entry = entry.set("percentage", integral) }
          yield entry
        }
      }
      yield {id: item.id, atMs: item.atMs, source: item.source, message: item.message, deferred: item.deferred, versions: versions, comparable: item.comparable}
    }
  }
  Ok(ResultData(payload: {project: project, worker: history.worker, enabled: history.enabled, sync: sync, deployments: serialized}, warnings:, identities: {deploymentIds: [item.id for item in listed], versionIds: version_ids}))
}
