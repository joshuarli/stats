##! Typed API responses, validation and value decoders for the dashboard.
use history_decode

## One API response body with status and media type.
export type ApiResponse = {status: Int, media: Str, body: Bytes}
## One rendered page response.
export type Page = {status: Int, media: Str, body: Bytes}
## A host list entry.
export type Host = {hostId: Str, name: Str, createdAtMs: Int, revoked: Bool, lastReceivedAtMs: Int?, online: Bool, freshness: Str?, retiredAtMs: Int?, retiredReason: Str?, guestOf: Str?}
## Host system facts.
export type HostSystem = {reportedAtMs: Int, agent: Str, hostname: Str, os: Str?, kernel: Str, arch: Str, cpuModel: Str?, cpuThreads: Int, cpuCores: Int?, cpuSockets: Int?, cpuMaxMhz: Int?}
## One health check name and state.
export type ServiceCheck = {name: Str, status: Str}
## Current service probe state.
export type ServiceHealth = {status: Str, atMs: Int?, ms: Int?, httpStatus: Int?, reason: Str?, checks: List[ServiceCheck]}
## One deployment version share.
export type DeploymentVersion = {id: Str, percentage: Float}
## A recorded deployment marker.
export type MarkerDeployment = {id: Str, atMs: Int, source: Str, message: Str?, versions: List[DeploymentVersion], deferred: Bool}
## Registered service with latest deployment and health.
export type Service = {name: Str, hostIds: List[Str], healthUrl: Str?, unit: Str?, lifecycle: Str, createdAtMs: Int, expectedProducers: Int?, latestStatus: Str?, latestDeployment: MarkerDeployment?, health: ServiceHealth?}
## One probe history bar.
export type HealthBar = {atMs: Int, probes: Int, up: Int, meanMs: Float?}
## Service probe history.
export type ServiceHealthHistory = {service: Str, fromMs: Int, toMs: Int, stepMs: Int, bars: List[HealthBar]}
## One cgroup resource point.
export type ResourcePoint = {atMs: Int, cpuCores: Float?, memoryBytes: Float?, ioBytesPerSec: Float?}
## One service's cgroup resource series.
export type ServiceResources = {name: Str, points: List[ResourcePoint]}
## One host's service resource history.
export type HostServiceResources = {hostId: Str, fromMs: Int, toMs: Int, stepMs: Int, resolution: Str, services: List[ServiceResources]}
## Version metadata and tags for deployment history.
export type VersionMeta = {id: Str, tag: Str?, message: Str?}
## Marker association for a deployment.
export type HistoryMarker = {deploymentId: Str, markerId: Str, hostIds: List[Str]}
## Deployment history response.
export type DeploymentHistory = {projectId: Str, worker: Str, enabled: Bool, deployments: List[MarkerDeployment], versions: List[VersionMeta], markers: List[HistoryMarker]}
## A comparison time window.
export type Bounds = {fromMs: Int, toMs: Int}
## One deployment comparison metric row.
export type MetricComparison = {metric: Str, label: Str, unit: Str, before: Float?, after: Float?, delta: Float?, deltaPercent: Float?, verdict: Str, supersededBy: Str?, reason: Str?}
## One comparison source coverage row.
export type SourceStatus = {source: Str, status: Str, detail: Str}
## One work counter measurement.
export type WorkMeasurement = {key: Str, total: Float?, complete: Bool, durationPerUnitMs: Float?, cpuPerUnit: Float?, ioPerUnit: Float?, reason: Str?}
## One five-minute work bucket.
export type WorkBucket = {atMs: Int, successes: Float, failures: Float}
## One side of a work comparison.
export type WorkSide = {successes: Float, failures: Float, failureRate: Float?, meanDurationMs: Float?, throughputPerMinute: Float?, work: List[WorkMeasurement], buckets: List[WorkBucket]}
## One operation's work comparison.
export type WorkSummary = {operation: Str, before: WorkSide, after: WorkSide}
## Deployment comparison response.
export type ServiceComparison = {deploymentId: Str, window: Str, before: Bounds, after: Bounds, reasons: List[Str], reasonCodes: List[Str], warnings: List[Str], metrics: List[MetricComparison], sources: List[SourceStatus], work: List[WorkSummary], hostIds: List[Str]}
## One issue summary row.
export type IssueSummary = {fingerprint: Str, name: Str, operation: Str?, frame: Str?, state: Str, occurrences: Int, firstAtMs: Int, lastAtMs: Int, versions: Int, firstVersion: Str?, lastVersion: Str?}
## One issue page.
export type IssuePage = {items: List[IssueSummary], next: Str?}
## One stack frame.
export type OccurrenceFrame = {fn: Str?, file: Str, line: Int, column: Int}
## One issue occurrence.
export type Occurrence = {id: Int, invocationKey: Str, traceId: Str?, atMs: Int, version: Str?, source: Str, operation: Str?, name: Str, message: Str?, frames: List[OccurrenceFrame]}
## One occurrence page.
export type OccurrencePage = {items: List[Occurrence], next: Str?}
## Application summary totals.
export type ApplicationTotals = {events: Int, failed: Int, cancelled: Int, requests: Int, requestDurationMsSum: Float, requestDurationMsMax: Float, status2xx: Int, status3xx: Int, status4xx: Int, status5xx: Int, durationMsSum: Float, durationMsMax: Float, firstAtMs: Int, lastAtMs: Int}
## One application summary bucket.
export type SummaryBucket = {atMs: Int, events: Int, failed: Int, cancelled: Int, requests: Int, requestDurationMsSum: Float, requestDurationMsMax: Float, status2xx: Int, status3xx: Int, status4xx: Int, status5xx: Int, durationMsSum: Float, durationMsMax: Float, firstAtMs: Int, lastAtMs: Int}
## One application operation summary.
export type SummaryOperation = {operation: Str, events: Int, failed: Int, cancelled: Int, requests: Int, requestDurationMsSum: Float, requestDurationMsMax: Float, status2xx: Int, status3xx: Int, status4xx: Int, status5xx: Int, durationMsSum: Float, durationMsMax: Float, firstAtMs: Int, lastAtMs: Int}
## Application telemetry summary response.
export type ApplicationSummary = {fromMs: Int, toMs: Int, stepMs: Int, totals: ApplicationTotals?, openIssues: Int, buckets: List[SummaryBucket], operations: List[SummaryOperation], moreOperations: Bool}
## One stored application event reduced for display.
export type AppEvent = {id: Str, service: Str, atMs: Int, operation: Str, outcome: Str, durationMs: Int, work: Map[Float], release: Str, errorCode: Str?, diagnosticMessage: Str?}

## HTTP status message used by API reads.
export pure status_message(status: Int) -> Str {
  if status == 401 or status == 403 { return "Open Stats from a device on the tailnet." }
  if status == 404 { return "No telemetry is stored for this target." }
  if status == 503 { return "The telemetry service is not configured correctly." }
  if status == 429 { return "Telemetry is rate limited. Try again shortly." }
  f"The telemetry service returned {status}."
}

## Look up one fetched response by target.
export pure lookup(responses: Map[ApiResponse], target: Str) -> Result[ApiResponse, Error] {
  match responses.get(target) {
    Ok(found) => Ok(found)
    Err(_) => fail "The telemetry service could not be reached."
  }
}

## Decode a history frame response with the history client messages.
export pure read_history_bundle(response: ApiResponse) -> Result[history_decode.Bundle, Error] {
  if non_2xx(response) { fail status_message(response.status) }
  let media = response.media.split(";")[0].trim().lower()
  if media != "application/vnd.stats.history.v1" { fail "The response was not telemetry history. Open Stats from a device on the tailnet." }
  match history_decode.decode_bundle(response.body) {
    Ok(found) => Ok(found)
    Err(_) => fail "The response did not match the telemetry contract."
  }
}

pure non_2xx(response: ApiResponse) -> Bool {
  response.status < 200 or response.status >= 300
}

## Decode a JSON API response body or fail with the client message.
export pure json_value(response: ApiResponse) -> Result[Any, Error] {
  if non_2xx(response) { fail status_message(response.status) }
  let media = response.media.split(";")[0].trim().lower()
  if media != "application/json" { fail "The response was not telemetry JSON. Open Stats from a device on the tailnet." }
  let text = response.body.utf8()?
  match json.decode(text) {
    Ok(value) => Ok(value)
    Err(_) => fail "The response was not valid JSON."
  }
}

pure contract_error() -> Bool {
  false
}

pure number_value(value: Any) -> Result[Float, Error] {
  match value.require(Int) {
    Ok(found) => Ok(found.float())
    Err(_) => value.require(Float)
  }
}

pure int_value(value: Any) -> Result[Int, Error] {
  match value.require(Int) {
    Ok(found) => Ok(found)
    Err(_) => {
      let found = value.require(Float)?
      let rounded = found.floor()?
      if rounded.float() != found { fail "expected an integer" }
      Ok(rounded)
    }
  }
}

pure safe_int(value: Any) -> Result[Int, Error] {
  let found = int_value(value)?
  if found < 0 or found > 9007199254740991 { fail "expected a safe nonnegative integer" }
  Ok(found)
}

pure nullable_int(map: Record, key: Str) -> Result[Int?, Error] {
  let raw = map.get(key)?
  if raw == null { return Ok(null) }
  Ok(safe_int(raw)?)
}

pure nullable_str(map: Record, key: Str) -> Result[Str?, Error] {
  let raw = map.get(key)?
  if raw == null { return Ok(null) }
  Ok(raw.require(Str)?)
}

pure req_str(map: Record, key: Str) -> Result[Str, Error] {
  map.get(key)?.require(Str)
}

pure req_bool(map: Record, key: Str) -> Result[Bool, Error] {
  map.get(key)?.require(Bool)?
}

pure req_int(map: Record, key: Str) -> Result[Int, Error] {
  safe_int(map.get(key)?)
}

pure req_float(map: Record, key: Str) -> Result[Float, Error] {
  number_value(map.get(key)?)
}

pure req_list(map: Record, key: Str) -> Result[List[Any], Error] {
  map.get(key)?.require(List[Any])?
}

pure req_obj(map: Record, key: Str) -> Result[Record, Error] {
  map.get(key)?.require(Record)?
}

pure str_list(value: Any) -> Result[List[Str], Error] {
  let items = value.require(List[Any])?
  var out: List[Str] = []
  for item in items { out += [item.require(Str)?] }
  Ok(out)
}

pure host_entries(value: Any) -> Result[List[Host], Error] {
  let root = value.require(Record)?
  let rows = req_list(root, "hosts")?
  var out: List[Host] = []
  for raw in rows {
    let map = raw.require(Record)?
    let host_id = req_str(map, "hostId")?
    let name = req_str(map, "name")?
    let created = req_int(map, "createdAtMs")?
    let revoked = req_bool(map, "revoked")?
    let received = nullable_int(map, "lastReceivedAtMs")?
    let online = req_bool(map, "online")?
    var freshness: Str? = null
    if "freshness" in map {
      let raw_fresh = map.get("freshness")?
      if raw_fresh != null {
        let state = req_str(raw_fresh.require(Record)?, "state")?
        if state not in ["reporting", "stale", "offline", "awaiting-first-observation", "unknown"] { fail "invalid freshness" }
        freshness = state
      }
    }
    var retired_at: Int? = null
    var retired_reason: Str? = null
    if "retired" in map {
      let raw_retired = map.get("retired")?
      if raw_retired != null {
        let retired = raw_retired.require(Record)?
        retired_at = req_int(retired, "atMs")?
        retired_reason = req_str(retired, "reason")?
      }
    }
    var guest: Str? = null
    if "guestOf" in map { guest = nullable_str(map, "guestOf")? }
    out += [Host(hostId: host_id, name: name, createdAtMs: created, revoked: revoked, lastReceivedAtMs: received, online: online, freshness: freshness, retiredAtMs: retired_at, retiredReason: retired_reason, guestOf: guest)]
  }
  Ok(out)
}

## Decode the host list response.
export pure read_hosts(response: ApiResponse) -> Result[List[Host], Error] {
  let value = json_value(response)?
  match host_entries(value) {
    Ok(found) => Ok(found)
    Err(_) => { fail "The response did not match the telemetry contract." }
  }
}

pure system_value(value: Any) -> Result[HostSystem, Error] {
  let root = value.require(Record)?
  let system = req_obj(root, "system")?
  let cpu = req_obj(system, "cpu")?
  let reported = req_int(root, "reportedAtMs")?
  let agent = req_str(system, "agent")?
  let hostname = req_str(system, "hostname")?
  let kernel = req_str(system, "kernel")?
  let arch = req_str(system, "arch")?
  var os: Str? = null
  if "os" in system { os = nullable_str(system, "os")? }
  var model: Str? = null
  if "model" in cpu { model = nullable_str(cpu, "model")? }
  let threads = req_int(cpu, "threads")?
  var cores: Int? = null
  var sockets: Int? = null
  var max_mhz: Int? = null
  if "cores" in cpu { cores = nullable_int(cpu, "cores")? }
  if "sockets" in cpu { sockets = nullable_int(cpu, "sockets")? }
  if "maxMhz" in cpu { max_mhz = nullable_int(cpu, "maxMhz")? }
  Ok(HostSystem(reportedAtMs: reported, agent: agent, hostname: hostname, os: os, kernel: kernel, arch: arch, cpuModel: model, cpuThreads: threads, cpuCores: cores, cpuSockets: sockets, cpuMaxMhz: max_mhz))
}

## Decode host system details; 404 means the host has not reported them.
export pure read_system(response: ApiResponse) -> Result[HostSystem?, Error] {
  if response.status == 404 { return Ok(null) }
  let value = json_value(response)?
  match system_value(value) {
    Ok(found) => Ok(found)
    Err(_) => { fail "The response did not match the telemetry contract." }
  }
}

pure decode_health(value: Any) -> Result[ServiceHealth?, Error] {
  if value == null { return Ok(null) }
  let map = value.require(Record)?
  let status = req_str(map, "status")?
  if status == "unprobed" or status == "missing" {
    return Ok(ServiceHealth(status:, atMs: null, ms: null, httpStatus: null, reason: null, checks: []))
  }
  if status != "ok" and status != "degraded" and status != "down" { fail "invalid service health" }
  let ms = req_int(map, "ms")?
  let at_ms = req_int(map, "atMs")?
  let http = nullable_int(map, "httpStatus")?
  let reason = nullable_str(map, "reason")?
  let raw_checks = req_list(map, "checks")?
  var checks: List[ServiceCheck] = []
  for raw in raw_checks {
    let check = raw.require(Record)?
    let name = req_str(check, "name")?
    let check_status = req_str(check, "status")?
    if check_status != "degraded" and check_status != "down" { fail "invalid check" }
    checks += [ServiceCheck(name:, status: check_status)]
  }
  Ok(ServiceHealth(status:, atMs: at_ms, ms: ms, httpStatus: http, reason: reason, checks:))
}

pure decode_versions(value: Any) -> Result[List[DeploymentVersion], Error] {
  let items = value.require(List[Any])?
  var out: List[DeploymentVersion] = []
  for raw in items {
    let map = raw.require(Record)?
    let id = req_str(map, "id")?
    let percentage = req_float(map, "percentage")?
    out += [DeploymentVersion(id:, percentage:)]
  }
  Ok(out)
}

pure decode_deployment(value: Any) -> Result[MarkerDeployment, Error] {
  let map = value.require(Record)?
  let id = req_str(map, "id")?
  let at_ms = req_int(map, "atMs")?
  let source = req_str(map, "source")?
  let message = if "message" in map { nullable_str(map, "message")? } else { null }
  let versions = decode_versions(map.get("versions")?)?
  let deferred = if "deferred" in map { req_bool(map, "deferred")? } else { false }
  Ok(MarkerDeployment(id:, atMs: at_ms, source:, message:, versions:, deferred:))
}

type LatestFields = {status: Str, deployment: MarkerDeployment?}

pure decode_latest(value: Any) -> Result[LatestFields, Error] {
  let map = value.require(Record)?
  let status = req_str(map, "status")?
  if status == "none" or status == "unavailable" { return Ok(LatestFields(status:, deployment: null)) }
  if status != "available" { fail "invalid latest deployment" }
  let deployment = decode_deployment(map.get("deployment")?)?
  Ok(LatestFields(status:, deployment:))
}

pure decode_service(value: Any) -> Result[Service, Error] {
  let map = value.require(Record)?
  let name = req_str(map, "name")?
  let host_ids = str_list(map.get("hostIds")?)?
  let health_url = nullable_str(map, "healthUrl")?
  let unit = nullable_str(map, "unit")?
  let lifecycle = if "lifecycle" in map { (nullable_str(map, "lifecycle")? ?? "continuous") } else { "continuous" }
  let created = req_int(map, "createdAtMs")?
  var expected: Int? = null
  if "expectedProducers" in map { expected = nullable_int(map, "expectedProducers")? }
  var latest_status: Str? = null
  var latest_deployment: MarkerDeployment? = null
  if "latestDeployment" in map {
    match decode_latest(map.get("latestDeployment")?) {
      Ok(found) => { latest_status = found.status; latest_deployment = found.deployment }
      Err(_) => { latest_status = "unavailable" }
    }
  }
  var health: ServiceHealth? = null
  if "health" in map {
    match decode_health(map.get("health")?) {
      Ok(found) => health = found
      Err(_) => fail "invalid service health"
    }
  }
  Ok(Service(name:, hostIds: host_ids, healthUrl: health_url, unit:, lifecycle:, createdAtMs: created, expectedProducers: expected, latestStatus: latest_status, latestDeployment: latest_deployment, health:))
}

## Decode the services list response.
export pure read_services(response: ApiResponse) -> Result[List[Service], Error] {
  let value = json_value(response)?
  match {
    let root = value.require(Record)?
    let rows = req_list(root, "services")?
    if rows.len() > 1000 { fail "too many services" }
    var out: List[Service] = []
    for raw in rows { out += [decode_service(raw)?] }
    Ok(out)
  } {
    Ok(found) => Ok(found)
    Err(_) => { fail "The response did not match the telemetry contract." }
  }
}

## Decode a service probe health history.
export pure read_service_health(response: ApiResponse, service: Str) -> Result[ServiceHealthHistory, Error] {
  let value = json_value(response)?
  match {
    let root = value.require(Record)?
    if req_str(root, "service")? != service { fail "health service mismatch" }
    let from_ms = req_int(root, "fromMs")?
    let to_ms = req_int(root, "toMs")?
    let step_ms = req_int(root, "stepMs")?
    let raw_bars = req_list(root, "bars")?
    var bars: List[HealthBar] = []
    for raw in raw_bars {
      let map = raw.require(Record)?
      let probes = req_int(map, "probes")?
      let up = req_int(map, "up")?
      if up > probes { fail "invalid health bar" }
      let at_ms = req_int(map, "atMs")?
      var mean: Float? = null
      let raw_mean = map.get("meanMs")?
      if raw_mean != null {
        let found = number_value(raw_mean)?
        if found < 0.0 { fail "invalid health latency" }
        mean = found
      }
      bars += [HealthBar(atMs: at_ms, probes:, up:, meanMs: mean)]
    }
    Ok(ServiceHealthHistory(service:, fromMs: from_ms, toMs: to_ms, stepMs: step_ms, bars:))
  } {
    Ok(found) => Ok(found)
    Err(_) => { fail "The response did not match the telemetry contract." }
  }
}

## Decode host cgroup service resources.
export pure read_host_resources(response: ApiResponse, host_id: Str) -> Result[HostServiceResources, Error] {
  let value = json_value(response)?
  match {
    let root = value.require(Record)?
    let id = req_str(root, "hostId")?
    let resolution = req_str(root, "resolution")?
    if resolution != "1m" and resolution != "1h" { fail "invalid resolution" }
    let from_ms = req_int(root, "fromMs")?
    let to_ms = req_int(root, "toMs")?
    let step_ms = req_int(root, "stepMs")?
    let raw_services = req_list(root, "services")?
    var services: List[ServiceResources] = []
    for raw in raw_services {
      let map = raw.require(Record)?
      let name = req_str(map, "name")?
      let raw_points = req_list(map, "points")?
      var points: List[ResourcePoint] = []
      for raw_point in raw_points {
        let point = raw_point.require(Record)?
        let at_ms = req_int(point, "atMs")?
        let cpu = if "cpuCores" in point { nullable_level(point.get("cpuCores")?)? } else { null }
        let mem = if "memoryBytes" in point { nullable_level(point.get("memoryBytes")?)? } else { null }
        let io = if "ioBytesPerSec" in point { nullable_level(point.get("ioBytesPerSec")?)? } else { null }
        points += [ResourcePoint(atMs: at_ms, cpuCores: cpu, memoryBytes: mem, ioBytesPerSec: io)]
      }
      services += [ServiceResources(name:, points:)]
    }
    Ok(HostServiceResources(hostId: id, fromMs: from_ms, toMs: to_ms, stepMs: step_ms, resolution:, services:))
  } {
    Ok(found) => Ok(found)
    Err(_) => { fail "The response did not match the telemetry contract." }
  }
}

pure nullable_level(value: Any) -> Result[Float?, Error] {
  if value == null { return Ok(null) }
  let found = number_value(value)?
  if found < 0.0 { fail "invalid level" }
  Ok(found)
}

pure deployment_error(response: ApiResponse, what: Str) -> Result[Any, Error] {
  if non_2xx(response) { fail f"{what} unavailable ({response.status})" }
  let text = response.body.utf8()?
  match json.decode(text) {
    Ok(value) => Ok(value)
    Err(_) => fail f"Invalid {what.lower()} response"
  }
}

pure deployment_history_value(value: Any, service: Str) -> Result[DeploymentHistory, Error] {
  let root = value.require(Record)?
  if req_str(root, "projectId")? != service { fail "service history mismatch" }
  let worker = req_str(root, "worker")?
  let enabled = req_bool(root, "enabled")?
  let raw_deployments = req_list(root, "deployments")?
  var deployments: List[MarkerDeployment] = []
  for raw in raw_deployments { deployments += [decode_deployment(raw)?] }
  var ids: List[Str] = []
  for deployment in deployments {
    if deployment.id in ids { fail "duplicate deployment" }
    ids += [deployment.id]
  }
  var versions: List[VersionMeta] = []
  if "versions" in root {
    let raw_versions = req_list(root, "versions")?
    for raw in raw_versions {
      let map = raw.require(Record)?
      let id = req_str(map, "id")?
      let tag = if "tag" in map { nullable_str(map, "tag")? } else { null }
      let message = if "message" in map { nullable_str(map, "message")? } else { null }
      versions += [VersionMeta(id:, tag:, message:)]
    }
  }
  var markers: List[HistoryMarker] = []
  if "markers" in root {
    let raw_markers = req_list(root, "markers")?
    for raw in raw_markers {
      let map = raw.require(Record)?
      let marker_id = req_str(map, "markerId")?
      let deployment_id = req_str(map, "deploymentId")?
      let host_ids = str_list(map.get("hostIds")?)?
      markers += [HistoryMarker(deploymentId: deployment_id, markerId: marker_id, hostIds: host_ids)]
    }
  }
  if markers.len() != deployments.len() { fail "service markers do not match deployments" }
  for marker in markers {
    if marker.deploymentId not in ids { fail "marker deployment unknown" }
  }
  Ok(DeploymentHistory(projectId: service, worker:, enabled:, deployments:, versions:, markers:))
}

## Decode service deployment history with deployment read errors.
export pure read_deployments(response: ApiResponse, service: Str) -> Result[DeploymentHistory, Error] {
  let value = deployment_error(response, "Deployment history")?
  match deployment_history_value(value, service) {
    Ok(found) => Ok(found)
    Err(_) => fail "Invalid deployment history response"
  }
}

pure decode_bounds(value: Any) -> Result[Bounds, Error] {
  let map = value.require(Record)?
  Ok(Bounds(fromMs: req_int(map, "fromMs")?, toMs: req_int(map, "toMs")?))
}

pure decode_metric_comparison(value: Any) -> Result[MetricComparison, Error] {
  let map = value.require(Record)?
  let metric = req_str(map, "metric")?
  let label = req_str(map, "label")?
  let unit = req_str(map, "unit")?
  let before = if "before" in map { nullable_number(map, "before")? } else { null }
  let after = if "after" in map { nullable_number(map, "after")? } else { null }
  let delta = if "delta" in map { nullable_number(map, "delta")? } else { null }
  let delta_percent = if "deltaPercent" in map { nullable_number(map, "deltaPercent")? } else { null }
  let verdict = req_str(map, "verdict")?
  if verdict not in ["improved", "regressed", "unchanged", "insufficient-data", "confounded"] { fail "invalid verdict" }
  let superseded = if "supersededBy" in map { nullable_str(map, "supersededBy")? } else { null }
  let reason = if "reason" in map { nullable_str(map, "reason")? } else { null }
  Ok(MetricComparison(metric:, label:, unit:, before:, after:, delta:, deltaPercent: delta_percent, verdict:, supersededBy: superseded, reason:))
}

pure nullable_number(map: Record, key: Str) -> Result[Float?, Error] {
  let raw = map.get(key)?
  if raw == null { return Ok(null) }
  Ok(number_value(raw)?)
}

pure decode_source(value: Any) -> Result[SourceStatus, Error] {
  let map = value.require(Record)?
  let source = req_str(map, "source")?
  if source not in ["hosts", "cgroup", "probe", "application"] { fail "invalid source" }
  let status = req_str(map, "status")?
  if status != "available" and status != "unavailable" { fail "invalid source status" }
  let detail = req_str(map, "detail")?
  Ok(SourceStatus(source:, status:, detail:))
}

pure decode_work_measurement(value: Any) -> Result[WorkMeasurement, Error] {
  let map = value.require(Record)?
  let key = req_str(map, "key")?
  let total = nullable_number(map, "total")?
  let complete = req_bool(map, "complete")?
  let duration = if "durationPerUnitMs" in map { nullable_number(map, "durationPerUnitMs")? } else { null }
  let cpu = if "cpuPerUnit" in map { nullable_number(map, "cpuPerUnit")? } else { null }
  let io = if "ioPerUnit" in map { nullable_number(map, "ioPerUnit")? } else { null }
  let reason = if "reason" in map { nullable_str(map, "reason")? } else { null }
  Ok(WorkMeasurement(key:, total:, complete:, durationPerUnitMs: duration, cpuPerUnit: cpu, ioPerUnit: io, reason:))
}

pure decode_work_side(value: Any) -> Result[WorkSide, Error] {
  let map = value.require(Record)?
  let successes = req_float(map, "successes")?
  let failures = req_float(map, "failures")?
  let failure_rate = if "failureRate" in map { nullable_number(map, "failureRate")? } else { null }
  let mean = if "meanDurationMs" in map { nullable_number(map, "meanDurationMs")? } else { null }
  let throughput = if "throughputPerMinute" in map { nullable_number(map, "throughputPerMinute")? } else { null }
  var work: List[WorkMeasurement] = []
  for raw in req_list(map, "work")? { work += [decode_work_measurement(raw)?] }
  var buckets: List[WorkBucket] = []
  for raw in req_list(map, "buckets")? {
    let bucket = raw.require(Record)?
    buckets += [WorkBucket(atMs: req_int(bucket, "atMs")?, successes: req_float(bucket, "successes")?, failures: req_float(bucket, "failures")?)]
  }
  Ok(WorkSide(successes:, failures:, failureRate: failure_rate, meanDurationMs: mean, throughputPerMinute: throughput, work:, buckets:))
}

pure decode_work_summary(value: Any) -> Result[WorkSummary, Error] {
  let map = value.require(Record)?
  let operation = req_str(map, "operation")?
  let before = decode_work_side(map.get("before")?)?
  let after = decode_work_side(map.get("after")?)?
  Ok(WorkSummary(operation:, before:, after:))
}

## Decode a deployment comparison response.
export pure read_comparison(response: ApiResponse, deployment_id: Str, window: Str) -> Result[ServiceComparison, Error] {
  let value = deployment_error(response, "Deployment comparison")?
  match {
    let root = value.require(Record)?
    if req_str(root, "deploymentId")? != deployment_id { fail "comparison deployment mismatch" }
    if req_str(root, "window")? != window { fail "comparison window mismatch" }
    let before = decode_bounds(root.get("before")?)?
    let after = decode_bounds(root.get("after")?)?
    let reasons = str_list(root.get("reasons")?)?
    let reason_codes = str_list(root.get("reasonCodes")?)?
    let warnings = str_list(root.get("warnings")?)?
    var metrics: List[MetricComparison] = []
    for raw in req_list(root, "metrics")? { metrics += [decode_metric_comparison(raw)?] }
    var sources: List[SourceStatus] = []
    for raw in req_list(root, "sources")? { sources += [decode_source(raw)?] }
    var work: List[WorkSummary] = []
    if "work" in root {
      for raw in req_list(root, "work")? { work += [decode_work_summary(raw)?] }
    }
    let host_ids = str_list(root.get("hostIds")?)?
    Ok(ServiceComparison(deploymentId: deployment_id, window:, before:, after:, reasons:, reasonCodes: reason_codes, warnings:, metrics:, sources:, work:, hostIds: host_ids))
  } {
    Ok(found) => Ok(found)
    Err(_) => fail "Invalid deployment comparison response"
  }
}

pure observe_error(response: ApiResponse) -> Result[Any, Error] {
  if non_2xx(response) { fail f"The observability collector is unavailable ({response.status})" }
  let text = response.body.utf8()?
  match json.decode(text) {
    Ok(value) => Ok(value)
    Err(_) => fail "The observability collector sent an invalid response"
  }
}

pure issue_value(raw: Any) -> Result[IssueSummary, Error] {
  let map = raw.require(Record)?
  let fingerprint = req_str(map, "fingerprint")?
  let name = req_str(map, "name")?
  let operation = nullable_str(map, "operation")?
  let frame = nullable_str(map, "frame")?
  let state = req_str(map, "state")?
  if state != "open" and state != "resolved" { fail "invalid issue state" }
  let occurrences = req_int(map, "occurrences")?
  let first_at = req_int(map, "firstAtMs")?
  let last_at = req_int(map, "lastAtMs")?
  let versions = req_int(map, "versions")?
  let first_version = nullable_str(map, "firstVersion")?
  let last_version = nullable_str(map, "lastVersion")?
  Ok(IssueSummary(fingerprint:, name:, operation:, frame:, state:, occurrences:, firstAtMs: first_at, lastAtMs: last_at, versions:, firstVersion: first_version, lastVersion: last_version))
}

## Decode an issue page from the observability collector.
export pure read_issues(response: ApiResponse) -> Result[IssuePage, Error] {
  let value = observe_error(response)?
  match {
    let root = value.require(Record)?
    let raw_items = req_list(root, "items")?
    if raw_items.len() > 100 { fail "too many issues" }
    var items: List[IssueSummary] = []
    for raw in raw_items { items += [issue_value(raw)?] }
    let next = if "next" in root { nullable_str(root, "next")? } else { null }
    Ok(IssuePage(items:, next: next))
  } {
    Ok(found) => Ok(found)
    Err(_) => fail "The observability collector sent an invalid response"
  }
}

pure occurrence_value(raw: Any) -> Result[Occurrence, Error] {
  let map = raw.require(Record)?
  let id = req_int(map, "id")?
  let invocation = req_str(map, "invocationKey")?
  let trace = nullable_str(map, "traceId")?
  let at_ms = req_int(map, "atMs")?
  let version = nullable_str(map, "version")?
  let source = req_str(map, "source")?
  let operation = nullable_str(map, "operation")?
  let name = req_str(map, "name")?
  let message = nullable_str(map, "message")?
  var frames: List[OccurrenceFrame] = []
  for raw_frame in req_list(map, "frames")? {
    let frame = raw_frame.require(Record)?
    let fn = nullable_str(frame, "fn")?
    let file = req_str(frame, "file")?
    let line = req_int(frame, "line")?
    let column = req_int(frame, "column")?
    frames += [OccurrenceFrame(fn:, file:, line:, column:)]
  }
  Ok(Occurrence(id:, invocationKey: invocation, traceId: trace, atMs: at_ms, version:, source:, operation:, name:, message:, frames:))
}

## Decode an occurrence page from the observability collector.
export pure read_occurrences(response: ApiResponse) -> Result[OccurrencePage, Error] {
  let value = observe_error(response)?
  match {
    let root = value.require(Record)?
    let raw_items = req_list(root, "items")?
    if raw_items.len() > 100 { fail "too many occurrences" }
    var items: List[Occurrence] = []
    for raw in raw_items { items += [occurrence_value(raw)?] }
    let next = if "next" in root { nullable_str(root, "next")? } else { null }
    Ok(OccurrencePage(items:, next: next))
  } {
    Ok(found) => Ok(found)
    Err(_) => fail "The observability collector sent an invalid response"
  }
}

type RawTotals = {events: Int, failed: Int, cancelled: Int, requests: Int, requestDurationMsSum: Float, requestDurationMsMax: Float, status2xx: Int, status3xx: Int, status4xx: Int, status5xx: Int, durationMsSum: Float, durationMsMax: Float, firstAtMs: Int, lastAtMs: Int}

pure decode_summary_totals(map: Record) -> Result[RawTotals, Error] {
  let events = safe_int(map.get("events")?)?
  let failed = safe_int(map.get("failed")?)?
  let cancelled = safe_int(map.get("cancelled")?)?
  let requests = safe_int(map.get("requests")?)?
  let request_sum = req_float(map, "requestDurationMsSum")?
  let request_max = req_float(map, "requestDurationMsMax")?
  let status2 = safe_int(map.get("status2xx")?)?
  let status3 = safe_int(map.get("status3xx")?)?
  let status4 = safe_int(map.get("status4xx")?)?
  let status5 = safe_int(map.get("status5xx")?)?
  let duration_sum = req_float(map, "durationMsSum")?
  let duration_max = req_float(map, "durationMsMax")?
  let first = safe_int(map.get("firstAtMs")?)?
  let last = safe_int(map.get("lastAtMs")?)?
  Ok(RawTotals(events:, failed:, cancelled:, requests:, requestDurationMsSum: request_sum, requestDurationMsMax: request_max, status2xx: status2, status3xx: status3, status4xx: status4, status5xx: status5, durationMsSum: duration_sum, durationMsMax: duration_max, firstAtMs: first, lastAtMs: last))
}

## Decode an application telemetry summary response.
export pure read_application_summary(response: ApiResponse) -> Result[ApplicationSummary, Error] {
  let value = json_value(response)?
  match {
    let root = value.require(Record)?
    if req_str(root, "provenance")? != "application" { fail "invalid provenance" }
    let from_ms = req_int(root, "fromMs")?
    let to_ms = req_int(root, "toMs")?
    let step_ms = req_int(root, "stepMs")?
    if from_ms >= to_ms or step_ms == 0 { fail "invalid window" }
    var totals: RawTotals? = null
    if "totals" in root {
      let raw = root.get("totals")?
      if raw != null { totals = decode_summary_totals(raw.require(Record)?)? }
    }
    let open_issues = req_int(root, "openIssues")?
    let raw_buckets = req_list(root, "buckets")?
    if raw_buckets.len() > 120 { fail "too many buckets" }
    var buckets: List[SummaryBucket] = []
    for raw in raw_buckets {
      let map = raw.require(Record)?
      let at_ms = req_int(map, "atMs")?
      let sums = decode_summary_totals(map)?
      if at_ms < from_ms or at_ms >= to_ms or sums.events == 0 { fail "invalid bucket" }
      buckets += [SummaryBucket(atMs: at_ms, events: sums.events, failed: sums.failed, cancelled: sums.cancelled, requests: sums.requests, requestDurationMsSum: sums.requestDurationMsSum, requestDurationMsMax: sums.requestDurationMsMax, status2xx: sums.status2xx, status3xx: sums.status3xx, status4xx: sums.status4xx, status5xx: sums.status5xx, durationMsSum: sums.durationMsSum, durationMsMax: sums.durationMsMax, firstAtMs: sums.firstAtMs, lastAtMs: sums.lastAtMs)]
    }
    let raw_operations = req_list(root, "operations")?
    if raw_operations.len() > 20 { fail "too many operations" }
    var operations: List[SummaryOperation] = []
    for raw in raw_operations {
      let map = raw.require(Record)?
      let operation = req_str(map, "operation")?
      let sums = decode_summary_totals(map)?
      operations += [SummaryOperation(operation:, events: sums.events, failed: sums.failed, cancelled: sums.cancelled, requests: sums.requests, requestDurationMsSum: sums.requestDurationMsSum, requestDurationMsMax: sums.requestDurationMsMax, status2xx: sums.status2xx, status3xx: sums.status3xx, status4xx: sums.status4xx, status5xx: sums.status5xx, durationMsSum: sums.durationMsSum, durationMsMax: sums.durationMsMax, firstAtMs: sums.firstAtMs, lastAtMs: sums.lastAtMs)]
    }
    let more = req_bool(root, "moreOperations")?
    let totals_out = if let found = totals { ApplicationTotals(events: found.events, failed: found.failed, cancelled: found.cancelled, requests: found.requests, requestDurationMsSum: found.requestDurationMsSum, requestDurationMsMax: found.requestDurationMsMax, status2xx: found.status2xx, status3xx: found.status3xx, status4xx: found.status4xx, status5xx: found.status5xx, durationMsSum: found.durationMsSum, durationMsMax: found.durationMsMax, firstAtMs: found.firstAtMs, lastAtMs: found.lastAtMs) } else { null }
    Ok(ApplicationSummary(fromMs: from_ms, toMs: to_ms, stepMs: step_ms, totals: totals_out, openIssues: open_issues, buckets:, operations:, moreOperations: more))
  } {
    Ok(found) => Ok(found)
    Err(_) => { fail "The response did not match the telemetry contract." }
  }
}

## Decode stored application events.
export pure read_application_events(response: ApiResponse) -> Result[List[AppEvent], Error] {
  let value = json_value(response)?
  match {
    let root = value.require(Record)?
    let raw_events = req_list(root, "events")?
    var out: List[AppEvent] = []
    for raw in raw_events {
      let row = raw.require(Record)?
      if req_str(row, "provenance")? != "application" { fail "invalid event provenance" }
      let event = req_obj(row, "event")?
      if req_int(event, "schemaVersion")? != 1 { fail "invalid event version" }
      let id = req_str(row, "eventId")?
      let service = req_str(row, "service")?
      let received = req_int(row, "receivedAtMs")?
      let event_id = req_str(event, "eventId")?
      let at_ms = req_int(event, "atMs")?
      let operation = req_str(event, "operation")?
      let outcome = req_str(event, "outcome")?
      let duration = req_int(event, "durationMs")?
      let work_map = req_obj(event, "work")?
      var work: Map[Float] = {}
      for key in work_map.keys() {
        let item = int_value(work_map.get(key)?)?
        if item < 0 { fail "invalid work value" }
        work[key] = item.float()
      }
      let release = req_str(event, "release")?
      let event_service = req_str(event, "service")?
      var error_code: Str? = null
      if "error" in event {
        let raw_error = event.get("error")?
        if raw_error != null { error_code = req_str(raw_error.require(Record)?, "code")? }
      }
      var diagnostic_message: Str? = null
      if "diagnostics" in event {
        let raw_diagnostics = event.get("diagnostics")?
        if raw_diagnostics != null {
          let diagnostics = raw_diagnostics.require(Record)?
          if req_int(diagnostics, "version")? != 1 { fail "invalid diagnostics" }
          let _ = req_str(diagnostics, "name")?
          diagnostic_message = req_str(diagnostics, "message")?
          let _ = str_list(diagnostics.get("frames")?)?
        }
      }
      let _ = received
      let _ = event_id
      let _ = event_service
      out += [AppEvent(id:, service:, atMs: at_ms, operation:, outcome:, durationMs: duration, work:, release:, errorCode: error_code, diagnosticMessage: diagnostic_message)]
    }
    Ok(out)
  } {
    Ok(found) => Ok(found)
    Err(_) => { fail "The response did not match the telemetry contract." }
  }
}
