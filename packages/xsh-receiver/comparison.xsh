##! Deployment comparison over host rollups and probe results.
use comparison_application
use counters
use gauge_json
use history_data
use linux_rollup
use observe_store
use query
use transport

const DEPLOYMENT_BUCKET_MS = 300000
const MIN_BUCKET_COVERAGE_MS = 150000
const SERVICE_SETTLE_MS = 900000
const MARKERS_LISTED = 1000
const PROBE_MIN_PRESENT_SHARE = 0.75
const DEPLOYMENT_RETENTION_MS = 2592000000
const HOUR_MS = 3600000
const UUID = rx"\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z"
const CAVEAT = "Resource levels and per-work ratios are descriptive, not causal. A per-work ratio is shown only when the resource is attributable and the work counter is complete; otherwise it is unavailable. Service CPU and I/O per work unit divide by observed work: producer drops, rejected batches and sequence gaps are not recorded, so completion is unproven."
const APPLICATION_WARNING = "Application latency is measured by the application; a successful event has outcome \"ok\". Application work counts are the application's own measurements, and a missing key makes that ratio unavailable. Service CPU and I/O per work unit are per observed work: completeness requires all reported producer sessions to reconcile their accepted, dropped, queued and sequence evidence through the window. Legacy or incomplete evidence remains unproven; a producer that never reported shows only in producer coverage. A five-minute bucket with no events while the service was up withholds ratios unless delivery reconciles."
const APPLICATION_FRAME_WARNING = "Application counts and work totals on interval-frame sides come from producer frames before detail sampling; completeness requires contiguous frames covering both windows without overflow."

type Bounds = {fromMs: Int, toMs: Int}
## Application read window bounds.
export type ApplicationWindow = {fromMs: Int, toMs: Int}
## Application telemetry evidence for one comparison request.
export enum ApplicationEvidence { NoReader, Failed, Read(observe_store.ExternalRead) }
## Reader that returns application telemetry for one window.
export type ApplicationReader = proc(service: Str, from_ms: Int, to_ms: Int) -> ApplicationEvidence
type ComparisonBounds = {before: Bounds, after: Bounds, readyAtMs: Int}
type DeploymentRec = {id: Str, atMs: Int, versionIds: List[Str], single: Bool}
type MarkerRec = {deploymentId: Str, hostIds: List[Str]}
type MetricSpec = {metric: Str, label: Str, unit: Str, floor: Float, source: Str, replaces: Str?}
type MetricValue = {spec: MetricSpec, before: Float?, after: Float?}
type MetricResult = {metric: Str, label: Str, unit: Str, before: Float?, after: Float?, delta: Float?, deltaPercent: Float?, verdict: Str, supersededBy: Str?, reason: Str?, reasonCode: Str?, basis: Str?}
type SideSpec = {deploymentId: Str?, versionIds: List[Str], fromMs: Int, toMs: Int}
type Spec = {before: SideSpec, after: SideSpec}
type Gate = {bounds: ComparisonBounds, reasons: List[Str], reasonCodes: List[Str], warnings: List[Str], before: SideSpec, after: SideSpec}
type RollupRow = {bucket_ms: Int, payload: Str}
type ProbeRow = {metric: Str, bucket_ms: Int, value: Any}
type MetricRow = {metric: Str, bucket_ms: Int, value: Float}
type ServiceInfo = {name: Str, host_ids: Str, health_url: Str?, expected_producers: Int?}
type ServiceMarkerRow = {marker_id: Str, host_ids: Str, payload: Str}
type MarkerPayload = {id: Str, atMs: Int, versions: List[Any]}
type PayloadMeta = {v: Int, bucketMs: Int, samples: Int, coverageMs: Int}
type GaugePair = {sum: Float, count: Int}
type ServiceCpu = {usec: Str, coveredMs: Int}
type ServiceIo = {readBytes: Str, writeBytes: Str, coveredMs: Int}
type ServiceGauge = {sum: Float, count: Int}
type MergedService = {cpu: ServiceCpu?, io: ServiceIo?, memory: ServiceGauge?}
type SourceStatus = {source: Str, status: Str, detail: Str}
type JudgeResult = {delta: Float?, deltaPercent: Float?, verdict: Str}
type DeploymentHistoryLocal = {deployments: List[DeploymentRec], markers: List[MarkerRec]}

pure metric_specs() -> List[MetricSpec] {
  [
    MetricSpec(metric: "host.cpu", label: "Host CPU used", unit: "%", floor: 2.0, source: "hosts", replaces: null),
    MetricSpec(metric: "service.cpu", label: "Service CPU used (cgroup)", unit: "cores", floor: 0.02, source: "cgroup", replaces: "host.cpu"),
    MetricSpec(metric: "host.memory", label: "Host memory used", unit: "%", floor: 2.0, source: "hosts", replaces: null),
    MetricSpec(metric: "service.memory", label: "Service memory used (cgroup)", unit: "B", floor: 1048576.0, source: "cgroup", replaces: "host.memory"),
    MetricSpec(metric: "host.pressure.cpu", label: "Host CPU pressure (some, 60 s)", unit: "%", floor: 1.0, source: "hosts", replaces: null),
    MetricSpec(metric: "host.pressure.memory", label: "Host memory pressure (some, 60 s)", unit: "%", floor: 1.0, source: "hosts", replaces: null),
    MetricSpec(metric: "host.pressure.io", label: "Host I/O pressure (some, 60 s)", unit: "%", floor: 1.0, source: "hosts", replaces: null),
    MetricSpec(metric: "host.net", label: "Host network throughput (rx + tx, excluding lo)", unit: "B/s", floor: 1024.0, source: "hosts", replaces: null),
    MetricSpec(metric: "host.disk", label: "Host disk throughput (read + write)", unit: "B/s", floor: 1024.0, source: "hosts", replaces: null),
    MetricSpec(metric: "service.io", label: "Service I/O throughput (cgroup read + write)", unit: "B/s", floor: 1024.0, source: "cgroup", replaces: "host.disk"),
    MetricSpec(metric: "probe.health.ms", label: "Health probe mean response time", unit: "ms", floor: 10.0, source: "probe", replaces: null),
    MetricSpec(metric: "probe.health.failure", label: "Health probe failure share", unit: "%", floor: 1.0, source: "probe", replaces: null),
  ]
}

pure windows_for(at_ms: Int, window: Str) -> Result[ComparisonBounds, Error] {
  let duration = if window == "1h" { 3600000 } else if window == "6h" { 21600000 } else { 86400000 }
  let end = at_ms / DEPLOYMENT_BUCKET_MS * DEPLOYMENT_BUCKET_MS
  let delta = at_ms - end
  let ceil_at = if delta == 0 { at_ms } else { end + DEPLOYMENT_BUCKET_MS }
  let start = ceil_at + DEPLOYMENT_BUCKET_MS
  Ok(ComparisonBounds(
    before: Bounds(fromMs: end - duration, toMs: end),
    after: Bounds(fromMs: start, toMs: start + duration),
    readyAtMs: start + duration + SERVICE_SETTLE_MS
  ))
}

pure failed_response(status: Int, code: Str, message: Str) -> transport.Response {
  let body = f"{{\"error\":{{\"code\":{json.encode(code)?},\"message\":{json.encode(message)?}}}}}"
  transport.Response(status:, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null)
}

pure number_value(value: Any) -> Result[Float, Error] {
  if let Ok(integer) = value.require(Int) { return Ok(integer.float()) }
  value.require()
}

pure gauge_pair(value: Any) -> Result[GaugePair, Error] {
  guard let item = value.require(Map[Any]) else { fail "invalid rollup gauge" }
  let sum = number_value(item.get("sum")?)?
  guard let count_value = item.get("count")?.require(Int) else { fail "invalid rollup gauge count" }
  Ok(GaugePair(sum: sum, count: count_value))
}

pure number_json(value: Float) -> Str {
  if value != value { return "null" }
  if value > 1e308 or value < -1e308 { return "null" }
  linux_rollup.number_json(value)
}

pure json_level(value: Float?) -> Str {
  if let item = value { number_json(item) } else { "null" }
}

pure merge_service(target: MergedService?, add_row: Map[Any]) -> Result[MergedService, Error] {
  var cpu = if let prior = target { prior.cpu } else { null }
  var io = if let prior = target { prior.io } else { null }
  var memory = if let prior = target { prior.memory } else { null }
  if "cpu" in add_row {
    let item = add_row.get("cpu")?.require(Map[Any])?
    let usec = item.get("usec")?.require(Str)?
    let covered = item.get("coveredMs")?.require(Int)?
    if let prior = cpu {
      cpu = ServiceCpu(usec: counters.add(prior.usec, usec)?, coveredMs: prior.coveredMs + covered)
    } else {
      cpu = ServiceCpu(usec:, coveredMs: covered)
    }
  }
  if "io" in add_row {
    let item = add_row.get("io")?.require(Map[Any])?
    let read = item.get("readBytes")?.require(Str)?
    let write = item.get("writeBytes")?.require(Str)?
    let covered = item.get("coveredMs")?.require(Int)?
    if let prior = io {
      io = ServiceIo(readBytes: counters.add(prior.readBytes, read)?, writeBytes: counters.add(prior.writeBytes, write)?, coveredMs: prior.coveredMs + covered)
    } else {
      io = ServiceIo(readBytes: read, writeBytes: write, coveredMs: covered)
    }
  }
  if "memoryCurrent" in add_row {
    let gauge = gauge_pair(add_row.get("memoryCurrent")?)?
    if let prior = memory {
      memory = ServiceGauge(sum: prior.sum + gauge.sum, count: prior.count + gauge.count)
    } else {
      memory = ServiceGauge(sum: gauge.sum, count: gauge.count)
    }
  }
  Ok(MergedService(cpu:, io:, memory:))
}

pure sum_devices(target: Map[Any], source: Map[Any]) -> Result[Map[Any], Error] {
  var result = target
  for {key: id, value: raw} in source {
    guard let values = raw.require(Map[Any]) else { fail "invalid device rollup" }
    var inner: Map[Any] = {}
    if id in result {
      guard let existing = result.get(id)?.require(Map[Any]) else { fail "invalid device accumulator" }
      inner = existing
    }
    for {key: field, value: cell} in values {
      guard let text = cell.require(Str) else { fail "invalid device rollup counter" }
      var prior = "0"
      if field in inner {
        guard let existing = inner.get(field)?.require(Str) else { fail "invalid device rollup counter" }
        prior = existing
      }
      inner = inner.set(field, counters.add(prior, text)?)
    }
    result = result.set(id, inner)
  }
  Ok(result)
}

pure device_rate(map: Map[Any], key: Str, coverage: Float, multiplier: Float) -> Result[Float, Error] {
  if !(key in map) { return Ok(0.0) }
  let value = map.get(key)?
  if value == null { return Ok(0.0) }
  history_data.rate(value.require(Str)?, coverage, multiplier)
}

pure device_coverage(map: Map[Any], fallback: Float) -> Result[Float, Error] {
  if !("coveredMs" in map) { return Ok(fallback) }
  let value = map.get("coveredMs")?
  if value == null { return Ok(fallback) }
  history_data.counter(value.require(Str)?)
}

pure put_level(levels: Map[Any], metric: Str, value: Float?) -> Map[Any] {
  if let item = value {
    if item == item and item > -1e308 and item < 1e308 { return levels.set(metric, item) }
  }
  levels
}

pure bucket_levels(payloads: List[Str], service: Str) -> Result[Map[Any], Error] {
  var coverage = 0
  var has_cpu = false
  var cpu_user = "0"
  var cpu_system = "0"
  var cpu_total = "0"
  var has_mem_total = false
  var mem_total_sum = 0.0
  var mem_total_n = 0
  var has_mem_available = false
  var mem_available_sum = 0.0
  var mem_available_n = 0
  var has_psi_cpu = false
  var psi_cpu_sum = 0.0
  var psi_cpu_n = 0
  var has_psi_memory = false
  var psi_memory_sum = 0.0
  var psi_memory_n = 0
  var has_psi_io = false
  var psi_io_sum = 0.0
  var psi_io_n = 0
  var nets: Map[Any] = {}
  var disks: Map[Any] = {}
  var merged: MergedService? = null
  for payload in payloads {
    let raw = gauge_json.decode(payload)?.value
    guard let fields = raw.require(Map[Any]) else { fail "invalid rollup payload" }
    let metadata = raw.require(PayloadMeta)?
    coverage += metadata.coverageMs
    if "cpu" in fields {
      let cpu = fields.get("cpu")?.require(Map[Any])?
      let user = cpu.get("user")?.require(Str)?
      let system = cpu.get("system")?.require(Str)?
      let total = cpu.get("total")?.require(Str)?
      if !has_cpu {
        has_cpu = true
        cpu_user = user
        cpu_system = system
        cpu_total = total
      } else {
        cpu_user = counters.add(cpu_user, user)?
        cpu_system = counters.add(cpu_system, system)?
        cpu_total = counters.add(cpu_total, total)?
      }
    }
    if "gauges" in fields {
      let gauge_map = fields.get("gauges")?.require(Map[Any])?
      if "mem.total" in gauge_map {
        let item = gauge_pair(gauge_map.get("mem.total")?)?
        if has_mem_total {
          mem_total_sum += item.sum
          mem_total_n += item.count
        } else {
          has_mem_total = true
          mem_total_sum = item.sum
          mem_total_n = item.count
        }
      }
      if "mem.available" in gauge_map {
        let item = gauge_pair(gauge_map.get("mem.available")?)?
        if has_mem_available {
          mem_available_sum += item.sum
          mem_available_n += item.count
        } else {
          has_mem_available = true
          mem_available_sum = item.sum
          mem_available_n = item.count
        }
      }
    }
    if "psi" in fields {
      let ps = fields.get("psi")?.require(Map[Any])?
      for group in ["cpu", "memory", "io"] {
        if group in ps {
          let group_map = ps.get(group)?.require(Map[Any])?
          if "some60" in group_map {
            let item = gauge_pair(group_map.get("some60")?)?
            if group == "cpu" {
              if has_psi_cpu { psi_cpu_sum += item.sum; psi_cpu_n += item.count } else { has_psi_cpu = true; psi_cpu_sum = item.sum; psi_cpu_n = item.count }
            } else if group == "memory" {
              if has_psi_memory { psi_memory_sum += item.sum; psi_memory_n += item.count } else { has_psi_memory = true; psi_memory_sum = item.sum; psi_memory_n = item.count }
            } else {
              if has_psi_io { psi_io_sum += item.sum; psi_io_n += item.count } else { has_psi_io = true; psi_io_sum = item.sum; psi_io_n = item.count }
            }
          }
        }
      }
    }
    if "nets" in fields {
      let map = fields.get("nets")?.require(Map[Any])?
      nets = sum_devices(nets, map)?
    }
    if "disks" in fields {
      let map = fields.get("disks")?.require(Map[Any])?
      disks = sum_devices(disks, map)?
    }
    if "services" in fields {
      let service_map = fields.get("services")?.require(Map[Any])?
      if service in service_map {
        let source = service_map.get(service)?.require(Map[Any])?
        merged = merge_service(merged, source)?
      }
    }
  }
  if coverage < MIN_BUCKET_COVERAGE_MS { return Ok({}) }
  let fallback = coverage.float()
  var levels: Map[Any] = {}
  if has_cpu {
    let total = history_data.counter(cpu_total)?
    if total > 0.0 {
      let used = (history_data.counter(cpu_user)? + history_data.counter(cpu_system)?) / total * 100.0
      levels = put_level(levels, "host.cpu", used)
    }
  }
  if has_mem_total and mem_total_n > 0 {
    let total = mem_total_sum / mem_total_n.float()
    if total > 0.0 and has_mem_available and mem_available_n > 0 {
      let available = mem_available_sum / mem_available_n.float()
      levels = put_level(levels, "host.memory", (total - available) / total * 100.0)
    }
  }
  if has_psi_cpu and psi_cpu_n > 0 { levels = put_level(levels, "host.pressure.cpu", psi_cpu_sum / psi_cpu_n.float()) }
  if has_psi_memory and psi_memory_n > 0 { levels = put_level(levels, "host.pressure.memory", psi_memory_sum / psi_memory_n.float()) }
  if has_psi_io and psi_io_n > 0 { levels = put_level(levels, "host.pressure.io", psi_io_sum / psi_io_n.float()) }
  var net_sum = 0.0
  var net_count = 0
  for id in nets.keys() {
    let values = nets.get(id)?.require(Map[Any])?
    let device_cov = device_coverage(values, fallback)?
    let rx = device_rate(values, "rxBytes", device_cov, 1.0)?
    let tx = device_rate(values, "txBytes", device_cov, 1.0)?
    if id != "lo" {
      net_sum += rx + tx
      net_count += 1
    }
  }
  if net_count > 0 { levels = put_level(levels, "host.net", net_sum) }
  var disk_sum = 0.0
  var disk_count = 0
  for id in disks.keys() {
    let values = disks.get(id)?.require(Map[Any])?
    let device_cov = device_coverage(values, fallback)?
    let read = device_rate(values, "readSectors", device_cov, 512.0)?
    let write = device_rate(values, "writeSectors", device_cov, 512.0)?
    disk_sum += read + write
    disk_count += 1
  }
  if disk_count > 0 { levels = put_level(levels, "host.disk", disk_sum) }
  if let service_rollup = merged {
    if let cpu = service_rollup.cpu {
      if cpu.coveredMs >= MIN_BUCKET_COVERAGE_MS {
        let cores = history_data.counter(cpu.usec)? / (cpu.coveredMs.float() * 1000.0)
        levels = put_level(levels, "service.cpu", cores)
      }
    }
    if let memory = service_rollup.memory {
      if memory.count > 0 { levels = put_level(levels, "service.memory", memory.sum / memory.count.float()) }
    }
    if let io = service_rollup.io {
      if io.coveredMs >= MIN_BUCKET_COVERAGE_MS {
        let rate = (history_data.counter(io.readBytes)? + history_data.counter(io.writeBytes)?) * 1000.0 / io.coveredMs.float()
        levels = put_level(levels, "service.io", rate)
      }
    }
  }
  Ok(levels)
}

proc host_levels(db: SqliteDb, service: Str, host_ids: List[Str], before: Bounds, after: Bounds) -> Result[List[MetricRow], Error] {
  var per_host: List[Map[Any]] = []
  for host_id in host_ids {
    let rows = sqlite.rows(db, "SELECT bucket_ms, payload FROM rollups WHERE host_id = ? AND resolution = '1m' AND bucket_ms >= ? AND bucket_ms < ? ORDER BY bucket_ms", [host_id, before.fromMs, after.toMs])?.require(List[RollupRow])?
    var grouped: Map[Any] = {}
    for row in rows {
      let bucket = row.bucket_ms / DEPLOYMENT_BUCKET_MS * DEPLOYMENT_BUCKET_MS
      let key = f"{bucket}"
      var list: List[Str] = []
      if key in grouped {
        guard let existing = grouped.get(key)?.require(List[Str]) else { fail "invalid grouped rollup" }
        list = existing
      }
      grouped = grouped.set(key, [@list, row.payload])
    }
    var host_map: Map[Any] = {}
    for key in grouped.keys() {
      guard let payloads = grouped.get(key)?.require(List[Str]) else { fail "invalid grouped rollup" }
      let levels = bucket_levels(payloads, service)?
      host_map = host_map.set(key, levels)
    }
    per_host += [host_map]
  }
  if per_host.is_empty() { return Ok([]) }
  var bucket_keys: List[Str] = []
  for host_map in per_host {
    for key in host_map.keys() {
      if !(key in bucket_keys) { bucket_keys += [key] }
    }
  }
  var result: List[MetricRow] = []
  for key in bucket_keys |> sort() {
    let bucket_ms = key as Int
    for spec in metric_specs() {
      if spec.source == "probe" { continue }
      var values: List[Float] = []
      var missing = false
      for host_map in per_host {
        if !(key in host_map) { missing = true; break }
        let levels = host_map.get(key)?.require(Map[Any])?
        if !(spec.metric in levels) { missing = true; break }
        values += [levels.get(spec.metric)?.require(Float)?]
      }
      if !missing and !values.is_empty() {
        var sum = 0.0
        for value in values { sum += value }
        result += [MetricRow(metric: spec.metric, bucket_ms: bucket_ms, value: sum / values.len().float())]
      }
    }
  }
  Ok(result)
}

pure bucket_rows(rows: List[MetricRow]) -> Map[Any] {
  var buckets: Map[Any] = {}
  for row in rows {
    let value = row.value
    if value != value or value < 0.0 { continue }
    if row.bucket_ms % DEPLOYMENT_BUCKET_MS != 0 { continue }
    let key = f"{row.bucket_ms}"
    var bucket: Map[Any] = {}
    if key in buckets {
      match buckets.get(key)?.require(Map[Any]) {
        Ok(found) => { bucket = found }
        Err(_) => { bucket = {} }
      }
    }
    bucket = bucket.set(row.metric, value)
    buckets = buckets.set(key, bucket)
  }
  buckets
}

pure present_mean(buckets: Map[Any], bounds: Bounds, metric: Str) -> Float? {
  var sum = 0.0
  var present = 0
  var expected = 0
  var at = bounds.fromMs
  while at < bounds.toMs {
    expected += 1
    let key = f"{at}"
    if key in buckets {
      match buckets.get(key)?.require(Map[Any]) {
        Ok(bucket) => {
          if metric in bucket {
            match bucket.get(metric)?.require(Float) {
              Ok(value) => {
                sum += value
                present += 1
              }
              Err(_) => {}
            }
          }
        }
        Err(_) => {}
      }
    }
    at += DEPLOYMENT_BUCKET_MS
  }
  if present == 0 or present.float() < expected.float() * PROBE_MIN_PRESENT_SHARE { return null }
  if sum != sum { return null }
  sum / present.float()
}

pure judge(before: Float?, after: Float?, floor: Float, blocked: Bool) -> JudgeResult {
  var delta: Float? = null
  var delta_percent: Float? = null
  if let left = before {
    if let right = after {
      delta = right - left
      if left != 0.0 { delta_percent = (right - left) / left * 100.0 }
    }
  }
  let changed = if let value = delta {
    let magnitude = if value < 0.0 { -value } else { value }
    var pass = magnitude >= floor
    if let percent = delta_percent {
      let percent_magnitude = if percent < 0.0 { -percent } else { percent }
      if percent_magnitude < 10.0 { pass = false }
    }
    pass
  } else { false }
  var verdict = "insufficient-data"
  if let value = delta {
    if blocked {
      verdict = "confounded"
    } else if changed {
      verdict = if value > 0.0 { "regressed" } else { "improved" }
    } else {
      verdict = "unchanged"
    }
  }
  JudgeResult(delta:, deltaPercent: delta_percent, verdict:)
}

proc iso_time(ms: Int) -> Result[Str, Error] {
  let base = time.format_ms(ms, "%Y-%m-%dT%H:%M:%S", utc: true)?
  let calendar = time.to_calendar_ms(ms, utc: true)?
  let millis = calendar.nanosecond / 1000000
  let text = if millis < 10 { f"00{millis}" } else if millis < 100 { f"0{millis}" } else { f"{millis}" }
  Ok(f"{base}.{text}Z")
}

proc read_deployments(db: SqliteDb, service: Str, now_ms: Int) -> Result[DeploymentHistoryLocal, Error] {
  let cutoff = (now_ms.float() - DEPLOYMENT_RETENTION_MS.float()).floor()?
  let rows = sqlite.rows(db, "SELECT marker_id, host_ids, payload FROM service_deployments WHERE service = ? AND at_ms >= ? ORDER BY at_ms DESC, rowid DESC LIMIT ?", [service, cutoff, MARKERS_LISTED])?.require(List[ServiceMarkerRow])?
  var deployments: List[DeploymentRec] = []
  var markers: List[MarkerRec] = []
  for row in rows {
    let payload = json.decode(row.payload)?.require(MarkerPayload)?
    let hosts = json.decode(row.host_ids)?.require(List[Str])?
    var versions: List[Str] = []
    let raw_versions = payload.versions
    for item in raw_versions {
      let version = item.require(Map[Any])?
      versions += [version.get("id")?.require(Str)?]
    }
    var single = false
    if raw_versions.len() == 1 {
      let first = raw_versions[0].require(Map[Any])?
      if first.get("percentage")?.require(Int)? == 100 { single = true }
    }
    deployments += [DeploymentRec(id: payload.id, atMs: payload.atMs, versionIds: versions, single: single)]
    markers += [MarkerRec(deploymentId: payload.id, hostIds: hosts)]
  }
  Ok(DeploymentHistoryLocal(deployments: deployments, markers: markers))
}

proc gate(deployment: DeploymentRec, deployments: List[DeploymentRec], window: Str, bounds: ComparisonBounds, now_ms: Int, truncated: Bool) -> Result[Gate, Error] {
  var reasons: List[Str] = []
  var reason_codes: List[Str] = []
  if now_ms < bounds.readyAtMs {
    reasons += ["Waiting for the full post-deployment window and analytics settlement."]
    reason_codes += ["not-ready"]
  }
  if bounds.before.fromMs < now_ms - 604800000 {
    reasons += ["Five-minute metrics have expired; hourly rollups cannot safely isolate this deployment."]
    reason_codes += ["expired"]
  }
  if truncated {
    reasons += ["Deployment history is truncated."]
    reason_codes += ["truncated"]
  }
  if !deployment.single {
    reasons += ["This deployment splits traffic between versions."]
    reason_codes += ["split"]
  }
  var previous: DeploymentRec? = null
  for item in deployments {
    if item.atMs < deployment.atMs {
      if let current = previous {
        if item.atMs > current.atMs { previous = item }
      } else {
        previous = item
      }
    }
  }
  var baseline_id = ""
  if let prior = previous {
    baseline_id = if prior.atMs == bounds.before.fromMs { prior.id } else { "" }
    if prior.atMs > bounds.before.fromMs {
      reasons += ["The baseline does not contain one known, stable deployment."]
      reason_codes += ["baseline-missing"]
    } else if !prior.single {
      reasons += ["The baseline splits traffic between versions."]
      reason_codes += ["baseline-split"]
    }
  } else {
    reasons += ["The baseline does not contain one known, stable deployment."]
    reason_codes += ["baseline-missing"]
  }
  for item in deployments {
    if item.id != deployment.id and item.atMs >= bounds.before.fromMs and item.atMs < bounds.after.toMs and item.id != baseline_id {
      reasons += ["Another deployment overlaps the comparison windows."]
      reason_codes += ["overlap"]
      break
    }
  }
  let previous_side = if let prior = previous {
    SideSpec(deploymentId: prior.id, versionIds: prior.versionIds, fromMs: bounds.before.fromMs, toMs: bounds.before.toMs)
  } else {
    SideSpec(deploymentId: null, versionIds: [], fromMs: bounds.before.fromMs, toMs: bounds.before.toMs)
  }
  let after_side = SideSpec(deploymentId: deployment.id, versionIds: deployment.versionIds, fromMs: bounds.after.fromMs, toMs: bounds.after.toMs)
  Ok(Gate(bounds:, reasons:, reasonCodes: reason_codes, warnings: [], before: previous_side, after: after_side))
}

proc missing_source_detail(subject: Str, sides: List[MetricValue], after: Bounds, now_ms: Int, neither: Str) -> Result[Str, Error] {
  var before_seen = false
  var after_seen = false
  for side in sides {
    if side.before != null { before_seen = true }
    if side.after != null { after_seen = true }
  }
  var open: Str? = null
  if now_ms < after.toMs { open = f"the after window is open until {iso_time(after.toMs)?}" }
  if before_seen and !after_seen {
    if let message = open { return Ok(f"{subject} reported before the marker; {message} and needs 75% of its five-minute buckets") }
    return Ok(f"{subject} reported before the marker but not after it")
  }
  if !before_seen and after_seen { return Ok(f"{subject} reported after the marker but not before it, so it has no baseline") }
  if before_seen and after_seen { return Ok(f"{subject} reported in each window, but no metric in both") }
  if let message = open { Ok(f"{subject} reported in neither window yet; {message}") } else { Ok(neither) }
}

proc source_statuses(service: Str, host_ids: List[Str], health_url: Str?, probe_source: Str, raw: List[MetricValue], metrics: List[MetricResult], after: Bounds, now_ms: Int, application_status: SourceStatus) -> Result[List[SourceStatus], Error] {
  var hosts_measured = false
  var cgroup_entries: List[MetricSpec] = []
  var probe_measured = false
  for spec in metric_specs() {
    var both = false
    for metric in metrics {
      if metric.metric == spec.metric and metric.before != null and metric.after != null { both = true }
    }
    if spec.source == "hosts" and both { hosts_measured = true }
    if spec.source == "cgroup" and both { cgroup_entries += [spec] }
    if spec.source == "probe" and both { probe_measured = true }
  }
  let hosts_text = f"{host_ids.len()} " + (if host_ids.len() == 1 { "host" } else { "hosts" })
  let host_sides = [item for item in raw if item.spec.source == "hosts"]
  let cgroup_sides = [item for item in raw if item.spec.source == "cgroup"]
  let probe_sides = [item for item in raw if item.spec.source == "probe"]
  let host_missing = missing_source_detail("Host rollups", host_sides, after, now_ms, "No host reported enough rollups in both windows")?
  var host_status = SourceStatus(source: "hosts", status: "unavailable", detail: host_missing + ".")
  if hosts_measured { host_status = SourceStatus(source: "hosts", status: "available", detail: hosts_text) }
  let cgroup_missing = missing_source_detail("The service's cgroup", cgroup_sides, after, now_ms, "No host reported the service's cgroup in both windows")?
  var cgroup_status = SourceStatus(source: "cgroup", status: "unavailable", detail: cgroup_missing + "; host metrics are used.")
  if !cgroup_entries.is_empty() {
    let names = [entry.metric for entry in cgroup_entries]
    let used_names = names.join(", ")
    cgroup_status = SourceStatus(source: "cgroup", status: "available", detail: f"{service} cgroup on {hosts_text}, used for {used_names}")
  }
  var probe_status = SourceStatus(source: "probe", status: "unavailable", detail: "")
  if health_url == null {
    probe_status = SourceStatus(source: "probe", status: "unavailable", detail: "The service has no health URL.")
  } else if probe_source == "not-probed" {
    probe_status = SourceStatus(source: "probe", status: "unavailable", detail: "This target runs no health probes; only the Node server records probe results.")
  } else if probe_measured {
    probe_status = SourceStatus(source: "probe", status: "available", detail: "health URL")
  } else {
    let probe_missing = missing_source_detail("Probe results", probe_sides, after, now_ms, "No probe results in both windows")?
    probe_status = SourceStatus(source: "probe", status: "unavailable", detail: probe_missing + ".")
  }
  Ok([host_status, cgroup_status, probe_status, application_status])
}

pure render_metric(metric: MetricResult) -> Result[Str, Error] {
  var extra = ""
  if let value = metric.supersededBy { extra += ",\"supersededBy\":" + json.encode(value)? }
  if let value = metric.reason { extra += ",\"reason\":" + json.encode(value)? }
  if let value = metric.basis { extra += ",\"basis\":" + json.encode(value)? }
  if let value = metric.reasonCode { extra += ",\"reasonCode\":" + json.encode(value)? }
  Ok("{\"metric\":" + json.encode(metric.metric)? + ",\"label\":" + json.encode(metric.label)? + ",\"unit\":" + json.encode(metric.unit)? + ",\"before\":" + json_level(metric.before) + ",\"after\":" + json_level(metric.after) + ",\"delta\":" + json_level(metric.delta) + ",\"deltaPercent\":" + json_level(metric.deltaPercent) + ",\"verdict\":" + json.encode(metric.verdict)? + extra + "}")
}

pure render_side(side: SideSpec) -> Result[Str, Error] {
  let id = if let value = side.deploymentId { json.encode(value)? } else { "null" }
  Ok("{\"deploymentId\":" + id + ",\"versionIds\":" + json.encode(side.versionIds)? + f",\"fromMs\":{side.fromMs},\"toMs\":{side.toMs}}}")
}

pure render_bounds(bounds: Bounds) -> Str {
  f"{{\"fromMs\":{bounds.fromMs},\"toMs\":{bounds.toMs}}}"
}

## Handle GET /services/NAME/deployments/ID/comparison.
export proc compare_route(db: SqliteDb, service_name: Str, deployment_id: Str, target: Str, now_ms: Int, probes_services: Bool = true, read_application: ApplicationReader? = null) -> Result[transport.Response, Error] {
  db.begin()
  defer { if db.in_transaction() { let _ = db.rollback() } }
  let services = sqlite.rows(db, "SELECT name, host_ids, health_url, expected_producers FROM services WHERE name = ?", [service_name])?.require(List[ServiceInfo])?
  if services.is_empty() {
    return Ok(failed_response(404, "not_found", "service not found"))
  }
  let service = services[0]
  let _ = json.decode(service.host_ids)?
  if !UUID.matches(deployment_id.lower()) {
    return Ok(failed_response(400, "invalid_request", "invalid deployment id"))
  }
  let items = query.params(target)
  let windows = query.all(items, "window")
  for key in query.keys(items) {
    if key != "window" {
      return Ok(failed_response(400, "invalid_request", "invalid comparison window"))
    }
  }
  if windows.len() > 1 {
    return Ok(failed_response(400, "invalid_request", "invalid comparison window"))
  }
  let window = if windows.is_empty() { "1h" } else { windows[0] }
  if window != "1h" and window != "6h" and window != "24h" {
    return Ok(failed_response(400, "invalid_request", "window must be one of 1h, 6h, 24h"))
  }
  let history = read_deployments(db, service_name, now_ms)?
  let wanted = deployment_id.lower()
  var deployment: DeploymentRec? = null
  for item in history.deployments {
    if item.id == wanted { deployment = item }
  }
  guard let chosen = deployment else {
    return Ok(failed_response(404, "not_found", "deployment not found"))
  }
  var marker: MarkerRec? = null
  for item in history.markers {
    if item.deploymentId == chosen.id { marker = item }
  }
  guard let chosen_marker = marker else {
    return Ok(failed_response(404, "not_found", "deployment not found"))
  }
  let bounds = windows_for(chosen.atMs, window)?
  let truncated = history.deployments.len() >= MARKERS_LISTED
  let checked = gate(chosen, history.deployments, window, bounds, now_ms, truncated)?
  let host_rows = host_levels(db, service_name, chosen_marker.hostIds, bounds.before, bounds.after)?
  let probe_rows = sqlite.rows(db, "SELECT metric, bucket_ms, value FROM project_samples WHERE project = ? AND bucket_ms >= ? AND bucket_ms < ? AND metric IN (?, ?)", [f"service:{service_name}", bounds.before.fromMs, bounds.after.toMs, "probe.health.up", "probe.health.ms"])?.require(List[ProbeRow])?
  var probe_metrics: List[MetricRow] = []
  for row in probe_rows {
    probe_metrics += [MetricRow(metric: row.metric, bucket_ms: row.bucket_ms, value: number_value(row.value)?)]
  }
  db.commit()
  let buckets = bucket_rows([@host_rows, @probe_metrics])
  let probe_up = present_mean(buckets, bounds.before, "probe.health.up")
  let probe_up_after = present_mean(buckets, bounds.after, "probe.health.up")
  var raw: List[MetricValue] = []
  for spec in metric_specs() {
    var before_value: Float? = null
    var after_value: Float? = null
    if spec.metric == "probe.health.failure" {
      if let up = probe_up { before_value = (1.0 - up) * 100.0 }
      if let up = probe_up_after { after_value = (1.0 - up) * 100.0 }
    } else {
      before_value = present_mean(buckets, bounds.before, spec.metric)
      after_value = present_mean(buckets, bounds.after, spec.metric)
    }
    raw += [MetricValue(spec:, before: before_value, after: after_value)]
  }
  var usable: List[Str] = []
  for item in raw {
    if item.before != null and item.after != null { usable += [item.spec.metric] }
  }
  let app_from_candidate = bounds.before.fromMs - DEPLOYMENT_BUCKET_MS
  let app_from = if app_from_candidate < 0 { 0 } else { app_from_candidate }
  let app_to_candidate = bounds.after.toMs + DEPLOYMENT_BUCKET_MS
  let app_to = if now_ms < app_to_candidate { now_ms } else { app_to_candidate }
  var application_problem: Str? = null
  var application_events: List[observe_store.ExternalEventRecord] = []
  var application_frames: List[observe_store.IntervalFrameRecord] = []
  var application_removed: Int? = null
  if let reader = read_application {
    let evidence = reader(service_name, app_from, app_to)
    match evidence {
      NoReader => { application_problem = "this target has no application telemetry reader" }
      Failed => { application_problem = "the observe store did not answer" }
      Read(read) => {
        application_events = read.events
        if let frames = read.frames { application_frames = frames }
        application_removed = read.removedThroughMs
      }
    }
  } else {
    application_problem = "this target has no application telemetry reader"
  }
  var service_up: List[Int] = []
  for key in buckets.keys() {
    match buckets.get(key)?.require(Map[Any]) {
      Ok(bucket) => {
        var up = false
        if "probe.health.up" in bucket {
          match bucket.get("probe.health.up")?.require(Float) {
            Ok(value) => { if value > 0.0 { up = true } }
            Err(_) => {}
          }
        }
        if "service.cpu" in bucket { up = true }
        if up { service_up += [key as Int] }
      }
      Err(_) => {}
    }
  }
  let cpu_before = present_mean(buckets, bounds.before, "service.cpu")
  let cpu_after = present_mean(buckets, bounds.after, "service.cpu")
  let io_before = present_mean(buckets, bounds.before, "service.io")
  let io_after = present_mean(buckets, bounds.after, "service.io")
  let application_input = comparison_application.ApplicationInput(nowMs: now_ms, expectedProducers: service.expected_producers, beforeFromMs: bounds.before.fromMs, beforeToMs: bounds.before.toMs, afterFromMs: bounds.after.fromMs, afterToMs: bounds.after.toMs, readFromMs: app_from, serviceUp: service_up, cpuBefore: cpu_before, cpuAfter: cpu_after, ioBefore: io_before, ioAfter: io_after, gateReasons: checked.reasons, usableCount: usable.len(), events: application_events, frames: application_frames, removedThroughMs: application_removed, applicationProblem: application_problem)
  let application = comparison_application.compare_application(application_input)?
  var reasons: List[Str] = [item for item in checked.reasons]
  var reason_codes: List[Str] = [item for item in checked.reasonCodes]
  if application.noData {
    reasons += ["No source reported enough data in both windows; missing data is not zero."]
    reason_codes += ["no-data"]
  }
  let is_blocked = application.blocked
  var chosen_items: List[MetricResult] = []
  var superseded_items: List[MetricResult] = []
  for item in raw {
    if item.spec.source == "cgroup" and !(item.spec.metric in usable) { continue }
    var replacement: Str? = null
    for other in metric_specs() {
      if let replaced_metric = other.replaces {
        if replaced_metric == item.spec.metric and other.metric in usable { replacement = other.metric }
      }
    }
    let judged = judge(item.before, item.after, item.spec.floor, is_blocked)
    let result = MetricResult(metric: item.spec.metric, label: item.spec.label, unit: item.spec.unit, before: item.before, after: item.after, delta: judged.delta, deltaPercent: judged.deltaPercent, verdict: judged.verdict, supersededBy: replacement, reason: null, reasonCode: null, basis: null)
    if replacement == null { chosen_items += [result] } else { superseded_items += [result] }
  }
  var metrics: List[MetricResult] = [@chosen_items, @superseded_items]
  for item in application.workMetrics {
    let judged = judge(item.before, item.after, item.floor, is_blocked)
    metrics += [MetricResult(metric: item.metric, label: item.label, unit: item.unit, before: item.before, after: item.after, delta: judged.delta, deltaPercent: judged.deltaPercent, verdict: judged.verdict, supersededBy: null, reason: item.reason, reasonCode: item.reasonCode, basis: item.basis)]
  }
  var cgroup_used = false
  for spec in metric_specs() {
    if spec.source == "cgroup" and spec.metric in usable { cgroup_used = true }
  }
  let application_status = SourceStatus(source: application.applicationSource.source, status: application.applicationSource.status, detail: application.applicationSource.detail)
  let sources = source_statuses(service_name, chosen_marker.hostIds, service.health_url, if service.health_url == null { "no-health-url" } else if probes_services { "probed" } else { "not-probed" }, raw, metrics, bounds.after, now_ms, application_status)?
  var warnings: List[Str] = []
  for warning in application.producerWarnings { warnings += [warning] }
  warnings += [CAVEAT]
  if application.frameSides { warnings += [APPLICATION_FRAME_WARNING] }
  if cgroup_used {
    warnings += ["Host metrics include every process on the host; cgroup metrics cover only the processes in the service's unit. Heuristic signals, not significance tests or proof of causation."]
  } else {
    warnings += ["Host rollups include every process on the host, not only this service. Heuristic signals, not significance tests or proof of causation."]
  }
  warnings += [APPLICATION_WARNING]
  warnings += ["Probe times are not user-request latency."]
  let metric_json = [render_metric(metric)? for metric in metrics]
  let source_json = [f"{{\"source\":{json.encode(source.source)?},\"status\":{json.encode(source.status)?},\"detail\":{json.encode(source.detail)?}}}" for source in sources]
  let reason_json = json.encode(reasons)?
  let code_json = json.encode(reason_codes)?
  let warning_json = json.encode(warnings)?
  let body = "{\"deploymentId\":" + json.encode(chosen.id)? + ",\"window\":" + json.encode(window)? + ",\"before\":" + render_bounds(bounds.before) + ",\"after\":" + render_bounds(bounds.after) + f",\"readyAtMs\":{bounds.readyAtMs}" + ",\"spec\":{\"before\":" + render_side(checked.before)? + ",\"after\":" + render_side(checked.after)? + "},\"reasons\":" + reason_json + ",\"reasonCodes\":" + code_json + ",\"warnings\":" + warning_json + ",\"metrics\":[" + metric_json.join(",") + "],\"hostIds\":" + json.encode(chosen_marker.hostIds)? + ",\"sources\":[" + source_json.join(",") + "],\"work\":" + application.workJson + ",\"applicationSuppression\":" + application.suppressionJson + ",\"applicationCoverage\":" + application.coverageJson + ",\"producerCoverage\":" + application.producerCoverageJson + "}"
  Ok(transport.Response(status: 200, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null))
}
