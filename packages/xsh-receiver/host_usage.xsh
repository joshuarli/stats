##! Host usage aggregates and per-host service resource series.
use counters
use gauge_json
use history_data
use linux_rollup
use query
use rolled_summary

const MINUTE_MS = 60000
const HOUR_MS = 3600000
const DAY_MS = 86400000
const MINUTE_RETENTION_MS = 604800000
const HOUR_RETENTION_MS = 2592000000
const SERVICE_RESOURCE_POINTS = 360

## Aligned whole-bucket window for host usage.
export type UsageWindow = {fromMs: Int, toMs: Int, bucketMs: Int}
## Resource series window for host service resources.
export type ResourceWindow = {fromMs: Int, toMs: Int, stepMs: Int, resolution: Str}

type Level = {mean: Float, peak: Float}
type DiskPoint = {readBytesPerSec: Float, writeBytesPerSec: Float, busyPct: Float?}
type NetPoint = {rxBytesPerSec: Float, txBytesPerSec: Float, rxDropsPerSec: Float, txDropsPerSec: Float?, rxErrorsPerSec: Float, txErrorsPerSec: Float}
type FsPoint = {total: Float, available: Float}
type DiskSample = {id: Str, point: DiskPoint}
type NetSample = {id: Str, point: NetPoint}
type FsSample = {id: Str, point: FsPoint}
type DiskBest = {id: Str, busy: Level, bytes: Level}
type NetBest = {id: Str, bytes: Level, faults: Level}
type FsBest = {id: Str, used: Level}
type FsAcc = {total_sum: Float, total_count: Int, avail_sum: Float, avail_count: Int}
type GaugePair = {sum: Float, count: Int}
type ServiceCpu = {usec: Str, coveredMs: Int}
type ServiceIo = {readBytes: Str, writeBytes: Str, coveredMs: Int}
type ServiceGauge = {sum: Float, count: Int}
type MergedService = {cpu: ServiceCpu?, io: ServiceIo?, memory: ServiceGauge?}
type Metadata = {v: Int, bucketMs: Int, samples: Int, coverageMs: Int}
type StoredPayload = {payload: Str}
type HostLife = {created_at_ms: Int, retired_at_ms: Int?, collection: Str?}
## One stored rollup row passed to service resource rendering.
export type ResourceRow = {bucketMs: Int, payload: Str}

## Whole buckets inside the usage request: minutes for a day, hours for more.
export pure usage_window(target: Str, now_ms: Int) -> UsageWindow? {
  let items = query.params(target)
  for key in query.keys(items) {
    if key != "fromMs" and key != "toMs" { return null }
  }
  let from_values = query.all(items, "fromMs")
  let to_values = query.all(items, "toMs")
  if from_values.len() != 1 or to_values.len() != 1 { return null }
  let from_text = from_values[0]
  let to_text = to_values[0]
  if !rx"\A[0-9]{1,15}\z".matches(from_text) or !rx"\A[0-9]{1,15}\z".matches(to_text) { return null }
  let from = from_text as Int
  let to = to_text as Int
  let to_ms = if to < now_ms { to } else { now_ms }
  let oldest = now_ms - HOUR_RETENTION_MS
  let requested = if from > oldest { from } else { oldest }
  let bucket = if to_ms - requested <= DAY_MS and requested >= now_ms - MINUTE_RETENTION_MS { MINUTE_MS } else { HOUR_MS }
  let from_ms = (requested + bucket - 1) / bucket * bucket
  if from_ms >= to_ms { return null }
  UsageWindow(fromMs: from_ms, toMs: to_ms, bucketMs: bucket)
}

## Resource series window: minute resolution up to two days, hourly otherwise.
export pure resource_window(target: Str, now_ms: Int, sample_interval_ms: Int = 0) -> ResourceWindow? {
  let items = query.params(target)
  for key in query.keys(items) {
    if key != "fromMs" and key != "toMs" { return null }
  }
  let from_values = query.all(items, "fromMs")
  let to_values = query.all(items, "toMs")
  if from_values.len() != 1 or to_values.len() != 1 { return null }
  var from: Int? = 0
  var to: Int? = 0
  if let text = query.first(items, "fromMs") { from = query.number_value(text) }
  if let text = query.first(items, "toMs") { to = query.number_value(text) }
  guard let from_ms_raw = from else { return null }
  guard let to_ms_raw = to else { return null }
  let to_ms = if to_ms_raw < now_ms { to_ms_raw } else { now_ms }
  let oldest = now_ms - HOUR_RETENTION_MS
  let from_ms = if from_ms_raw > oldest { from_ms_raw } else { oldest }
  if from_ms >= to_ms { return null }
  let resolution = if from_ms >= now_ms - MINUTE_RETENTION_MS and to_ms - from_ms <= 2 * DAY_MS { "1m" } else { "1h" }
  let unit = if resolution == "1m" { MINUTE_MS } else { HOUR_MS }
  let span = (to_ms - from_ms).float() / SERVICE_RESOURCE_POINTS.float()
  let widest = if span > sample_interval_ms.float() { span } else { sample_interval_ms.float() }
  guard let computed_steps = (widest / unit.float()).ceil() else { return null }
  var steps = computed_steps
  if steps < 1 { steps = 1 }
  let step = steps * unit
  let aligned = (from_ms / step) * step
  ResourceWindow(fromMs: aligned, toMs: to_ms, stepMs: step, resolution:)
}

pure number_json(value: Float) -> Str {
  linux_rollup.number_json(value)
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

pure string_field(map: Map[Any], key: Str) -> Result[Str?, Error] {
  if !(key in map) { return Ok(null) }
  let value = map.get(key)?
  if value == null { return Ok(null) }
  Ok(value.require(Str)?)
}

pure coverage_of(counters_map: Map[Any], fallback: Float) -> Result[Float, Error] {
  let text = string_field(counters_map, "coveredMs")?
  if let value = text { history_data.counter(value)? } else { Ok(fallback) }
}

pure device_point_disk(counters_map: Map[Any], fallback: Float) -> Result[DiskPoint, Error] {
  let coverage = coverage_of(counters_map, fallback)?
  let read = history_data.rate(string_field(counters_map, "readSectors")?, coverage, 512.0)?
  let write = history_data.rate(string_field(counters_map, "writeSectors")?, coverage, 512.0)?
  var busy: Float? = null
  if "ioMs" in counters_map {
    let io_ms = history_data.rate(string_field(counters_map, "ioMs")?, coverage, 1.0)?
    busy = io_ms / 1000.0 * 100.0
  }
  Ok(DiskPoint(readBytesPerSec: read, writeBytesPerSec: write, busyPct: busy))
}

pure device_point_net(counters_map: Map[Any], fallback: Float) -> Result[NetPoint, Error] {
  let coverage = coverage_of(counters_map, fallback)?
  let rx = history_data.rate(string_field(counters_map, "rxBytes")?, coverage, 1.0)?
  let tx = history_data.rate(string_field(counters_map, "txBytes")?, coverage, 1.0)?
  let rx_drops = history_data.rate(string_field(counters_map, "rxDrops")?, coverage, 1.0)?
  var tx_drops: Float? = null
  if "txDrops" in counters_map {
    tx_drops = history_data.rate(string_field(counters_map, "txDrops")?, coverage, 1.0)?
  }
  let rx_errors = history_data.rate(string_field(counters_map, "rxErrors")?, coverage, 1.0)?
  let tx_errors = history_data.rate(string_field(counters_map, "txErrors")?, coverage, 1.0)?
  Ok(NetPoint(rxBytesPerSec: rx, txBytesPerSec: tx, rxDropsPerSec: rx_drops, txDropsPerSec: tx_drops, rxErrorsPerSec: rx_errors, txErrorsPerSec: tx_errors))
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

pure fs_point(values: Map[Any]) -> Result[FsPoint, Error] {
  let total = gauge_pair(values.get("total")?)?
  let available = gauge_pair(values.get("available")?)?
  let total_count = if total.count < 1 { 1 } else { total.count }
  let available_count = if available.count < 1 { 1 } else { available.count }
  Ok(FsPoint(total: total.sum / total_count.float(), available: available.sum / available_count.float()))
}

pure merge_fs(target: Map[Any], source: Map[Any]) -> Result[Map[Any], Error] {
  var result = target
  for {key: id, value: raw} in source {
    guard let values = raw.require(Map[Any]) else { fail "invalid filesystem rollup" }
    let total = gauge_pair(values.get("total")?)?
    let available = gauge_pair(values.get("available")?)?
    var acc = FsAcc(total_sum: 0.0, total_count: 0, avail_sum: 0.0, avail_count: 0)
    if id in result {
      guard let existing = result.get(id)?.require(FsAcc) else { fail "invalid filesystem accumulator" }
      acc = existing
    }
    result = result.set(id, FsAcc(total_sum: acc.total_sum + total.sum, total_count: acc.total_count + total.count, avail_sum: acc.avail_sum + available.sum, avail_count: acc.avail_count + available.count))
  }
  Ok(result)
}

pure fs_point_combined(values: FsAcc) -> FsPoint {
  let total_count = if values.total_count < 1 { 1 } else { values.total_count }
  let available_count = if values.avail_count < 1 { 1 } else { values.avail_count }
  FsPoint(total: values.total_sum / total_count.float(), available: values.avail_sum / available_count.float())
}

pure point_cpu_used(point: rolled_summary.Point) -> Float? {
  guard let cpu = point.cpu else { return null }
  cpu.user + cpu.system
}

pure point_cpu_steal(point: rolled_summary.Point) -> Float? {
  guard let cpu = point.cpu else { return null }
  cpu.steal
}

pure point_cpu_waiting(point: rolled_summary.Point) -> Float? {
  guard let psi = point.psi else { return null }
  guard let group = psi.cpu else { return null }
  group.some60
}

pure point_memory_used(point: rolled_summary.Point) -> Float? {
  guard let mem = point.mem else { return null }
  guard let available = mem.available else { return null }
  if mem.total <= 0.0 { return null }
  (1.0 - available / mem.total) * 100.0
}

pure point_memory_waiting(point: rolled_summary.Point) -> Float? {
  guard let psi = point.psi else { return null }
  guard let group = psi.memory else { return null }
  group.some60
}

pure point_io_waiting(point: rolled_summary.Point) -> Float? {
  guard let psi = point.psi else { return null }
  guard let group = psi.io else { return null }
  group.some60
}

pure level_from(whole: Float?, points: List[Float?]) -> Level? {
  guard let mean = whole else { return null }
  var peak = mean
  for value in points {
    let chosen = if let item = value { item } else { mean }
    if chosen > peak { peak = chosen }
  }
  Level(mean:, peak:)
}

pure busiest_disk(whole: Map[Any], samples: List[DiskSample], ids: List[Str]) -> Result[DiskBest?, Error] {
  var best: DiskBest? = null
  for id in ids {
    let whole_map = whole.get(id)?.require(Map[Any])?
    let whole_point = device_point_disk(whole_map, 0.0)?
    let points = [sample.point for sample in samples if sample.id == id]
    let values_busy: List[Float?] = [point.busyPct for point in points]
    let values_bytes: List[Float?] = [point.readBytesPerSec + point.writeBytesPerSec for point in points]
    let whole_bytes = whole_point.readBytesPerSec + whole_point.writeBytesPerSec
    guard let busy = level_from(whole_point.busyPct, values_busy) else { continue }
    guard let bytes = level_from(whole_bytes, values_bytes) else { continue }
    let candidate = DiskBest(id:, busy:, bytes:)
    if let current = best {
      if current.busy.mean >= busy.mean { continue }
    }
    best = candidate
  }
  Ok(best)
}

pure busiest_net(whole: Map[Any], samples: List[NetSample], ids: List[Str]) -> Result[NetBest?, Error] {
  var best: NetBest? = null
  for id in ids {
    let whole_map = whole.get(id)?.require(Map[Any])?
    let whole_point = device_point_net(whole_map, 0.0)?
    let points = [sample.point for sample in samples if sample.id == id]
    let values_bytes: List[Float?] = [point.rxBytesPerSec + point.txBytesPerSec for point in points]
    let values_faults: List[Float?] = [point.rxDropsPerSec + (point.txDropsPerSec ?? 0.0) + point.rxErrorsPerSec + point.txErrorsPerSec for point in points]
    let whole_bytes = whole_point.rxBytesPerSec + whole_point.txBytesPerSec
    let whole_faults = whole_point.rxDropsPerSec + (whole_point.txDropsPerSec ?? 0.0) + whole_point.rxErrorsPerSec + whole_point.txErrorsPerSec
    guard let bytes = level_from(whole_bytes, values_bytes) else { continue }
    guard let faults = level_from(whole_faults, values_faults) else { continue }
    let candidate = NetBest(id:, bytes:, faults:)
    if let current = best {
      if current.bytes.mean >= bytes.mean { continue }
    }
    best = candidate
  }
  Ok(best)
}

pure fs_used(point: FsPoint) -> Float? {
  if point.total <= 0.0 { return null }
  (1.0 - point.available / point.total) * 100.0
}

pure busiest_fs(whole: Map[Any], samples: List[FsSample], ids: List[Str]) -> FsBest? {
  var best: FsBest? = null
  for id in ids {
    guard let raw_acc = whole.get(id) else { continue }
    guard let acc = raw_acc.require(FsAcc) else { continue }
    let whole_point = fs_point_combined(acc)
    let points = [sample.point for sample in samples if sample.id == id]
    let values = [fs_used(point) for point in points]
    guard let used = level_from(fs_used(whole_point), values) else { continue }
    let candidate = FsBest(id:, used:)
    if let current = best {
      if current.used.mean >= used.mean { continue }
    }
    best = candidate
  }
  best
}

pure optional_level_json(value: Level?) -> Result[Str, Error] {
  guard let item = value else { return Ok("null") }
  Ok("{\"mean\":" + number_json(item.mean) + ",\"peak\":" + number_json(item.peak) + "}")
}

proc list_payloads(db: SqliteDb, host_id: Str, resolution: Str, from_ms: Int, to_ms: Int) -> Result[List[Str], Error] {
  let rows = sqlite.rows(db, "SELECT payload FROM rollups WHERE host_id = ? AND resolution = ? AND bucket_ms >= ? AND bucket_ms < ? ORDER BY bucket_ms", [host_id, resolution, from_ms, to_ms])?.require(List[StoredPayload])?
  [row.payload for row in rows]
}

pure add_gauge_values(has: Bool, sum: Float, count: Int, incoming: GaugePair) -> GaugePair {
  let total = if has { sum + incoming.sum } else { incoming.sum }
  let n = if has { count + incoming.count } else { incoming.count }
  GaugePair(sum: total, count: n)
}

pure gauge_average(has: Bool, sum: Float, count: Int) -> Float? {
  if !has or count == 0 { return null }
  sum / count.float()
}

## Aggregate host usage for a host from its stored rollups.
export proc host_usage(db: SqliteDb, host_id: Str, window: UsageWindow, life: HostLife, sample_interval_ms: Int?) -> Result[Str, Error] {
  let resolution = if window.bucketMs == HOUR_MS { "1h" } else { "1m" }
  let payloads = list_payloads(db, host_id, resolution, window.fromMs, window.toMs)?
  let points = [rolled_summary.point(payload)? for payload in payloads]

  var cpu_present = false
  var cpu_user = "0"
  var cpu_system = "0"
  var cpu_idle = "0"
  var cpu_total = "0"
  var cpu_iowait = "0"
  var cpu_steal = "0"
  var has_iowait = false
  var has_steal = false
  var coverage_ms = 0
  var samples_total = 0
  var has_cpu_count = false
  var cpu_count_sum = 0.0
  var cpu_count_n = 0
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
  var disk_totals: Map[Any] = {}
  var net_totals: Map[Any] = {}
  var fs_totals: Map[Any] = {}
  var disk_samples: List[DiskSample] = []
  var net_samples: List[NetSample] = []
  var fs_samples: List[FsSample] = []

  for index in range(payloads.len()) {
    let payload = payloads[index]
    let raw = gauge_json.decode(payload)?.value
    guard let fields = raw.require(Map[Any]) else { fail "invalid rollup payload" }
    let metadata = raw.require(Metadata)?
    coverage_ms += metadata.coverageMs
    samples_total += metadata.samples
    let fallback = metadata.coverageMs.float()
    if "cpu" in fields {
      let cpu = fields.get("cpu")?.require(Map[Any])?
      let user = cpu.get("user")?.require(Str)?
      let system = cpu.get("system")?.require(Str)?
      let idle = cpu.get("idle")?.require(Str)?
      let total = cpu.get("total")?.require(Str)?
      let current_iowait = if "iowait" in cpu { cpu.get("iowait")?.require(Str)? } else { null }
      let current_steal = if "steal" in cpu { cpu.get("steal")?.require(Str)? } else { null }
      if !cpu_present {
        cpu_present = true
        cpu_user = user
        cpu_system = system
        cpu_idle = idle
        cpu_total = total
        has_iowait = current_iowait != null
        has_steal = current_steal != null
        if let value = current_iowait { cpu_iowait = value }
        if let value = current_steal { cpu_steal = value }
      } else {
        cpu_user = counters.add(cpu_user, user)?
        cpu_system = counters.add(cpu_system, system)?
        cpu_idle = counters.add(cpu_idle, idle)?
        cpu_total = counters.add(cpu_total, total)?
        if has_iowait and current_iowait != null {
          cpu_iowait = counters.add(cpu_iowait, current_iowait)?
        } else {
          has_iowait = false
        }
        if has_steal and current_steal != null {
          cpu_steal = counters.add(cpu_steal, current_steal)?
        } else {
          has_steal = false
        }
      }
    }
    if "gauges" in fields {
      let gauge_map = fields.get("gauges")?.require(Map[Any])?
      if "cpuCount" in gauge_map {
        let incoming = gauge_pair(gauge_map.get("cpuCount")?)?
        let combined = add_gauge_values(has_cpu_count, cpu_count_sum, cpu_count_n, incoming)
        has_cpu_count = true
        cpu_count_sum = combined.sum
        cpu_count_n = combined.count
      }
      if "mem.total" in gauge_map {
        let incoming = gauge_pair(gauge_map.get("mem.total")?)?
        let combined = add_gauge_values(has_mem_total, mem_total_sum, mem_total_n, incoming)
        has_mem_total = true
        mem_total_sum = combined.sum
        mem_total_n = combined.count
      }
      if "mem.available" in gauge_map {
        let incoming = gauge_pair(gauge_map.get("mem.available")?)?
        let combined = add_gauge_values(has_mem_available, mem_available_sum, mem_available_n, incoming)
        has_mem_available = true
        mem_available_sum = combined.sum
        mem_available_n = combined.count
      }
    }
    if "psi" in fields {
      let ps = fields.get("psi")?.require(Map[Any])?
      if "cpu" in ps {
        let group = ps.get("cpu")?.require(Map[Any])?
        if "some60" in group {
          let incoming = gauge_pair(group.get("some60")?)?
          let combined = add_gauge_values(has_psi_cpu, psi_cpu_sum, psi_cpu_n, incoming)
          has_psi_cpu = true
          psi_cpu_sum = combined.sum
          psi_cpu_n = combined.count
        }
      }
      if "memory" in ps {
        let group = ps.get("memory")?.require(Map[Any])?
        if "some60" in group {
          let incoming = gauge_pair(group.get("some60")?)?
          let combined = add_gauge_values(has_psi_memory, psi_memory_sum, psi_memory_n, incoming)
          has_psi_memory = true
          psi_memory_sum = combined.sum
          psi_memory_n = combined.count
        }
      }
      if "io" in ps {
        let group = ps.get("io")?.require(Map[Any])?
        if "some60" in group {
          let incoming = gauge_pair(group.get("some60")?)?
          let combined = add_gauge_values(has_psi_io, psi_io_sum, psi_io_n, incoming)
          has_psi_io = true
          psi_io_sum = combined.sum
          psi_io_n = combined.count
        }
      }
    }
    if "disks" in fields {
      let map = fields.get("disks")?.require(Map[Any])?
      disk_totals = sum_devices(disk_totals, map)?
      for id in map.keys() {
        let point = device_point_disk(map.get(id)?.require(Map[Any])?, fallback)?
        disk_samples += [DiskSample(id:, point:)]
      }
    }
    if "nets" in fields {
      let map = fields.get("nets")?.require(Map[Any])?
      net_totals = sum_devices(net_totals, map)?
      for id in map.keys() {
        let point = device_point_net(map.get(id)?.require(Map[Any])?, fallback)?
        net_samples += [NetSample(id:, point:)]
      }
    }
    if "filesystems" in fields {
      let map = fields.get("filesystems")?.require(Map[Any])?
      fs_totals = merge_fs(fs_totals, map)?
      for id in map.keys() {
        let point = fs_point(map.get(id)?.require(Map[Any])?)?
        fs_samples += [FsSample(id:, point:)]
      }
    }
  }

  var whole_cpu_used: Float? = null
  var whole_cpu_steal: Float? = null
  if cpu_present {
    let total = history_data.counter(cpu_total)?
    if total > 0.0 {
      whole_cpu_used = (history_data.counter(cpu_user)? + history_data.counter(cpu_system)?) / total * 100.0
      if has_steal { whole_cpu_steal = history_data.counter(cpu_steal)? / total * 100.0 }
    }
  }
  let whole_mem_total = gauge_average(has_mem_total, mem_total_sum, mem_total_n)
  let whole_mem_available = gauge_average(has_mem_available, mem_available_sum, mem_available_n)
  var whole_mem_used: Float? = null
  if let total = whole_mem_total {
    if let available = whole_mem_available {
      if total > 0.0 { whole_mem_used = (1.0 - available / total) * 100.0 }
    }
  }
  let whole_cpu_count = gauge_average(has_cpu_count, cpu_count_sum, cpu_count_n)
  let whole_psi_cpu = gauge_average(has_psi_cpu, psi_cpu_sum, psi_cpu_n)
  let whole_psi_memory = gauge_average(has_psi_memory, psi_memory_sum, psi_memory_n)
  let whole_psi_io = gauge_average(has_psi_io, psi_io_sum, psi_io_n)

  let cpu_used = level_from(whole_cpu_used, [point_cpu_used(point) for point in points])
  let cpu_steal_level = level_from(whole_cpu_steal, [point_cpu_steal(point) for point in points])
  let cpu_waiting = level_from(whole_psi_cpu, [point_cpu_waiting(point) for point in points])
  let memory_used = level_from(whole_mem_used, [point_memory_used(point) for point in points])
  let memory_waiting = level_from(whole_psi_memory, [point_memory_waiting(point) for point in points])
  let io_waiting = level_from(whole_psi_io, [point_io_waiting(point) for point in points])
  let disk = busiest_disk(disk_totals, disk_samples, disk_totals.keys() |> sort())?
  let network = busiest_net(net_totals, net_samples, net_totals.keys() |> sort())?
  let filesystem = busiest_fs(fs_totals, fs_samples, fs_totals.keys() |> sort())

  let life_from = life.created_at_ms
  let life_to = life.retired_at_ms ?? window.toMs
  let span_from = if window.fromMs > life_from { window.fromMs } else { life_from }
  let span_to = if window.toMs < life_to { window.toMs } else { life_to }
  let expected_ms = if span_to > span_from { span_to - span_from } else { 0 }
  let covered_ms = if payloads.is_empty() { 0 } else { coverage_ms }
  let cpu_count = if let value = whole_cpu_count { (value + 0.5).floor()? } else { null }
  let memory_bytes = whole_mem_total

  var disk_json = "null"
  if let item = disk {
    let busy = optional_level_json(item.busy)?
    let bytes = optional_level_json(item.bytes)?
    disk_json = "{\"id\":" + json.encode(item.id)? + ",\"busyPct\":" + busy + ",\"bytesPerSec\":" + bytes + "}"
  }
  var net_json = "null"
  if let item = network {
    let bytes = optional_level_json(item.bytes)?
    let faults = optional_level_json(item.faults)?
    net_json = "{\"id\":" + json.encode(item.id)? + ",\"bytesPerSec\":" + bytes + ",\"faultsPerSec\":" + faults + "}"
  }
  var fs_json = "null"
  if let item = filesystem {
    let used = optional_level_json(item.used)?
    fs_json = "{\"id\":" + json.encode(item.id)? + ",\"usedPct\":" + used + "}"
  }
  let used_text = optional_level_json(cpu_used)?
  let steal_text = optional_level_json(cpu_steal_level)?
  let cpu_wait_text = optional_level_json(cpu_waiting)?
  let memory_used_text = optional_level_json(memory_used)?
  let memory_wait_text = optional_level_json(memory_waiting)?
  let io_wait_text = optional_level_json(io_waiting)?
  let cpu_count_text = if let value = cpu_count { f"{value}" } else { "null" }
  let memory_text = if let value = memory_bytes { number_json(value) } else { "null" }
  var unavailable: List[Str] = []
  if cpu_used == null { unavailable += ["cpuUsedPct"] }
  if cpu_steal_level == null { unavailable += ["cpuStealPct"] }
  if cpu_waiting == null { unavailable += ["cpuWaitingPct"] }
  if memory_used == null { unavailable += ["memoryUsedPct"] }
  if memory_waiting == null { unavailable += ["memoryWaitingPct"] }
  if io_waiting == null { unavailable += ["ioWaitingPct"] }
  if disk == null { unavailable += ["disk"] }
  if filesystem == null { unavailable += ["filesystem"] }
  if network == null { unavailable += ["network"] }
  let unavailable_json = json.encode(unavailable)?
  Ok("{\"hostId\":" + json.encode(host_id)? + f",\"fromMs\":{window.fromMs},\"toMs\":{window.toMs},\"bucketMs\":{window.bucketMs},\"buckets\":{payloads.len()},\"coveredMs\":{covered_ms},\"expectedMs\":{expected_ms},\"cpuCount\":{cpu_count_text},\"memoryBytes\":{memory_text},\"cpuUsedPct\":{used_text},\"cpuStealPct\":{steal_text},\"cpuWaitingPct\":{cpu_wait_text},\"memoryUsedPct\":{memory_used_text},\"memoryWaitingPct\":{memory_wait_text},\"ioWaitingPct\":{io_wait_text},\"disk\":{disk_json},\"filesystem\":{fs_json},\"network\":{net_json},\"unavailable\":{unavailable_json}}}")
}

pure merge_service_rollup(target: MergedService?, add_row: Map[Any]) -> Result[MergedService, Error] {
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

pure service_point_json(rollup: MergedService, at_ms: Int) -> Result[Str, Error] {
  var cpu_json = "null"
  if let cpu = rollup.cpu {
    if cpu.coveredMs >= 1 {
      let cores = history_data.counter(cpu.usec)? / (cpu.coveredMs.float() * 1000.0)
      cpu_json = number_json(cores)
    }
  }
  var memory_json = "null"
  if let memory = rollup.memory {
    if memory.count > 0 { memory_json = number_json(memory.sum / memory.count.float()) }
  }
  var io_json = "null"
  if let io = rollup.io {
    if io.coveredMs >= 1 {
      let rate = (history_data.counter(io.readBytes)? + history_data.counter(io.writeBytes)?) * 1000.0 / io.coveredMs.float()
      io_json = number_json(rate)
    }
  }
  Ok(f"\"atMs\":{at_ms},\"cpuCores\":{cpu_json},\"memoryBytes\":{memory_json},\"ioBytesPerSec\":{io_json}")
}

## Render per-service resource points from stored rollup rows.
export proc host_service_resources(db: SqliteDb, host_id: Str, window: ResourceWindow, rows: List[ResourceRow]) -> Result[Str, Error] {
  var buckets: Map[Any] = {}
  for row in rows {
    if row.bucketMs < window.fromMs or row.bucketMs >= window.toMs { continue }
    let at_ms = window.fromMs + (row.bucketMs - window.fromMs) / window.stepMs * window.stepMs
    let at_key = f"{at_ms}"
    let payload = gauge_json.decode(row.payload)?.value.require(Map[Any])?
    if !("services" in payload) { continue }
    let services = payload.get("services")?.require(Map[Any])?
    for name in services.keys() {
      let source = services.get(name)?.require(Map[Any])?
      var series: Map[Any] = {}
      if name in buckets {
        let existing = buckets.get(name)?.require(Map[Any])?
        series = existing
      }
      var prior: MergedService? = null
      if at_key in series {
        prior = series.get(at_key)?.require(MergedService)?
      }
      let merged = merge_service_rollup(prior, source)?
      series = series.set(at_key, merged)
      buckets = buckets.set(name, series)
    }
  }
  let total_steps = ((window.toMs - window.fromMs).float() / window.stepMs.float()).ceil()?
  let ids = buckets.keys() |> sort()
  let services_json = collect {
    for name in ids {
      let series = buckets.get(name)?.require(Map[Any])?
      let point_items: List[Str] = collect {
        for index in range(total_steps) {
          let at_ms = window.fromMs + index * window.stepMs
          let at_key = f"{at_ms}"
          if at_key in series {
            let merged = series.get(at_key)?.require(MergedService)?
            yield "{" + service_point_json(merged, at_ms)? + "}"
          } else {
            yield f"{{\"atMs\":{at_ms},\"cpuCores\":null,\"memoryBytes\":null,\"ioBytesPerSec\":null}}"
          }
        }
      }
      yield "{\"name\":" + json.encode(name)? + ",\"points\":[" + point_items.join(",") + "]}"
    }
  }
  Ok("{\"hostId\":" + json.encode(host_id)? + f",\"fromMs\":{window.fromMs},\"toMs\":{window.toMs},\"stepMs\":{window.stepMs},\"resolution\":" + json.encode(window.resolution)? + ",\"services\":[" + services_json.join(",") + "]}")
}
