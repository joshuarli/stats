##! Transactional minute and hour rollups.
use collection
use counters
use device_rollup
use energy_metrics
use energy_rollup
use hour
use linux_rollup
use meter
use sample_record
use service_rollup

enum GaugeOrder { LoadGauge, MemoryGauge, PressureGauge, UptimeGauge, CpuCountGauge }
type Delta = {intervalMs: Int, cpu: sample_record.Cpu?, swap: sample_record.Swap?, gpu: energy_metrics.Gpu?, power: energy_metrics.Power?, services: Map[Any]?, disks: Map[Any], nets: Map[Any]}
type Raw = {payload: Str, delta: Str}
type Host = {collection: Str?}
type PendingHour = {host_id: Str, hour_ms: Int}
type StoredMinute = {payload: Str}
## Outcome of isolated hour finalization; failure keeps the error to report after commits.
export type Finalization = {processed: Int, failure: Str?}

const UPSERT = "INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT (host_id, resolution, bucket_ms) DO UPDATE SET coverage_ms = excluded.coverage_ms, partial = excluded.partial, payload = excluded.payload"

pure uptime_number(value: Str) -> Result[Float, Error] {
  fail "invalid uptime" when value.is_empty() or value.byte_len() > 20
  fail "invalid uptime" when value.byte_len() > 1 and value.starts_with("0")
  for digit in bytes.from_text(value) { fail "invalid uptime" when digit < 48 or digit > 57 }
  fail "invalid uptime" when value.byte_len() == 20 and value > "18446744073709551615"
  Ok(value as Float)
}

pure sum_cpu(a: sample_record.Cpu, b: sample_record.Cpu) -> Result[sample_record.Cpu, Error] {
  var iowait = null
  var steal = null
  if a.iowait != null and b.iowait != null { iowait = counters.add(a.iowait, b.iowait)? }
  if a.steal != null and b.steal != null { steal = counters.add(a.steal, b.steal)? }
  Ok(sample_record.Cpu(user: counters.add(a.user, b.user)?, system: counters.add(a.system, b.system)?, idle: counters.add(a.idle, b.idle)?, total: counters.add(a.total, b.total)?, iowait:, steal:))
}

proc minute(db: SqliteDb, host_id: Str, bucket: Int, interval_ms: Int?, tally: SqliteDb?) {
  let rows = meter.rows(db, tally, "SELECT payload, delta FROM samples WHERE host_id = ? AND at_ms >= ? AND at_ms < ? ORDER BY mono_ms", [host_id, bucket, bucket + 60000])?.require(List[Raw])?
  if rows.is_empty() {
    let _ = meter.execute(db, tally, "DELETE FROM rollups WHERE host_id = ? AND resolution = '1m' AND bucket_ms = ?", [host_id, bucket])?
    return
  }
  var coverage = 0
  var cpu: sample_record.Cpu? = null
  var cpu_count_sum = 0
  var cpu_count_samples = 0
  var uptime_sum = 0.0
  var uptime_samples = 0
  var load_one = 0.0
  var load_five = 0.0
  var load_fifteen = 0.0
  var load_samples = 0
  var memory_total = 0.0
  var memory_available = 0.0
  var memory_swap_used = 0.0
  var memory_samples = 0
  var pressure_warn = 0
  var pressure_critical = 0
  var pressure_samples = 0
  var swap: sample_record.Swap? = null
  var swap_covered = 0
  var devices = device_rollup.Devices(disks: [], nets: [])
  var linux = linux_rollup.empty()
  var energy = energy_rollup.empty()
  var services = service_rollup.empty()
  let gauge_order: List[GaugeOrder] = collect {
    for row in rows {
      let decoded = json.decode(row.payload)?
      let sample = decoded.require_exact(sample_record.Sample)?
      let fields = decoded.require(Record)?
      linux = linux_rollup.advance(linux, sample, fields)?
      fail "invalid load" if "load" in fields and sample.load == null
      if sample.load != null {
        yield .LoadGauge when load_samples == 0
        load_one += sample_record.load_number(sample.load.one)?
        load_five += sample_record.load_number(sample.load.five)?
        load_fifteen += sample_record.load_number(sample.load.fifteen)?
        load_samples += 1
      }
      fail "invalid memory" if "mem" in fields and sample.mem == null
      if sample.mem != null {
        let memory = sample.mem
        let raw_memory = fields.get("mem")?.require(Record)?
        fail "invalid memory" unless sample_record.valid_memory(memory, raw_memory)
        yield .MemoryGauge when memory_samples == 0
        memory_total += memory.total as Float
        memory_available += memory.available as Float
        memory_swap_used += memory.swapTotal as Float - memory.swapFree as Float
        memory_samples += 1
        if memory.pressure != null {
          yield .PressureGauge when pressure_samples == 0
          if memory.pressure != "normal" { pressure_warn += 100 }
          if memory.pressure == "critical" { pressure_critical += 100 }
          pressure_samples += 1
        }
      }
      if sample.uptimeMs != null {
        yield .UptimeGauge when uptime_samples == 0
        uptime_sum += uptime_number(sample.uptimeMs)?
        uptime_samples += 1
      }
      if sample.cpuCount != null {
        yield .CpuCountGauge when cpu_count_samples == 0
        fail "invalid cpu count" if sample.cpuCount < 1 or sample.cpuCount > 4096
        fail "cpu count sum exceeds exact range" if cpu_count_sum > 9007199254740991 - sample.cpuCount
        cpu_count_sum += sample.cpuCount
        cpu_count_samples += 1
      }
      let decoded_delta = json.decode(row.delta)?
      let delta = decoded_delta.require_exact(Delta)?
      let delta_fields = decoded_delta.require(Record)?
      fail "invalid swap delta" if "swap" in delta_fields and delta.swap == null
      if delta.swap != null {
        let difference = delta.swap
        fail "invalid swap delta" unless sample_record.valid_swap(difference)
        if swap == null { swap = difference } else { swap = sample_record.Swap(swapIn: counters.add(swap.swapIn, difference.swapIn)?, swapOut: counters.add(swap.swapOut, difference.swapOut)?) }
        swap_covered = linux_rollup.js_add(swap_covered, delta.intervalMs)
      }
      fail "negative interval" if delta.intervalMs < 0
      energy = energy_rollup.advance(energy, sample, fields, delta.gpu, delta.power, delta_fields, delta.intervalMs)?
      services = service_rollup.advance(services, sample.services, fields, row.delta, delta_fields, delta.intervalMs)?
      devices = device_rollup.advance(devices, row.delta, delta.intervalMs)?
      let step = if interval_ms != null and delta.intervalMs > interval_ms { interval_ms } else { delta.intervalMs }
      coverage = linux_rollup.js_add(coverage, step)
      if delta.cpu != null {
        if cpu == null { cpu = delta.cpu } else { cpu = sum_cpu(cpu, delta.cpu)? }
      }
    }
  }
  let partial = collection.partial(coverage, 60000, interval_ms)
  var cpu_json = ""
  if cpu != null {
    var optional = ""
    if cpu.iowait != null { optional += f""",\"iowait\":\"{cpu.iowait}\"""" }
    if cpu.steal != null { optional += f""",\"steal\":\"{cpu.steal}\"""" }
    cpu_json = f""",\"cpu\":{{\"user\":\"{cpu.user}\",\"system\":\"{cpu.system}\",\"idle\":\"{cpu.idle}\",\"total\":\"{cpu.total}\"{optional}}}"""
  }
  var swap_json = ""
  if swap != null { swap_json = f""",\"swap\":{{\"swapIn\":\"{swap.swapIn}\",\"swapOut\":\"{swap.swapOut}\",\"coveredMs\":{linux_rollup.js_int(swap_covered)}}}""" }
  let partial_json = if partial { "true" } else { "false" }
  let count = rows.len()
  let uptime_value = linux_rollup.number_json(uptime_sum)
  let uptime_gauge = f"""\"uptimeMs\":{{\"sum\":{uptime_value},\"count\":{uptime_samples}}}"""
  let cpu_gauge = f"""\"cpuCount\":{{\"sum\":{cpu_count_sum},\"count\":{cpu_count_samples}}}"""
  let load_one_json = linux_rollup.number_json(load_one)
  let load_five_json = linux_rollup.number_json(load_five)
  let load_fifteen_json = linux_rollup.number_json(load_fifteen)
  let load_gauges = f"""\"load.one\":{{\"sum\":{load_one_json},\"count\":{load_samples}}},\"load.five\":{{\"sum\":{load_five_json},\"count\":{load_samples}}},\"load.fifteen\":{{\"sum\":{load_fifteen_json},\"count\":{load_samples}}}"""
  let memory_total_json = linux_rollup.number_json(memory_total)
  let memory_available_json = linux_rollup.number_json(memory_available)
  let memory_swap_json = linux_rollup.number_json(memory_swap_used)
  let memory_gauges = f"""\"mem.total\":{{\"sum\":{memory_total_json},\"count\":{memory_samples}}},\"mem.available\":{{\"sum\":{memory_available_json},\"count\":{memory_samples}}},\"mem.swapUsed\":{{\"sum\":{memory_swap_json},\"count\":{memory_samples}}}"""
  let pressure_gauges = f"""\"mem.pressureWarnPct\":{{\"sum\":{pressure_warn},\"count\":{pressure_samples}}},\"mem.pressureCriticalPct\":{{\"sum\":{pressure_critical},\"count\":{pressure_samples}}}"""
  let fields: List[Str] = collect {
    for item in gauge_order {
      yield match item { LoadGauge => load_gauges, MemoryGauge => memory_gauges, PressureGauge => pressure_gauges, UptimeGauge => uptime_gauge, CpuCountGauge => cpu_gauge }
    }
  }
  let gauges = f"{{{fields.join(",")}}}"
  let disks = device_rollup.render(devices.disks)?
  let nets = device_rollup.render(devices.nets)?
  let psi = linux_rollup.psi(linux)?
  let filesystems = linux_rollup.filesystems(linux)?
  let block = linux_rollup.block(linux)?
  let energy_json = energy_rollup.render(energy)
  let services_json = service_rollup.render(services)?
  let payload = f"""{{\"v\":1,\"bucketMs\":{bucket},\"samples\":{linux_rollup.js_int(count)},\"coverageMs\":{linux_rollup.js_int(coverage)},\"partial\":{partial_json}{cpu_json}{swap_json}{energy_json},\"gauges\":{gauges},\"psi\":{psi},\"disks\":{disks},\"nets\":{nets},\"filesystems\":{filesystems}{block}{services_json}}}"""
  let partial_int = if partial { 1 } else { 0 }
  let _ = meter.execute(db, tally, UPSERT, [host_id, "1m", bucket, coverage, partial_int, payload])?
}

proc sample_interval(db: SqliteDb, host_id: Str, tally: SqliteDb?) -> Result[Int?, Error] {
  let hosts = meter.rows(db, tally, "SELECT collection FROM hosts WHERE host_id = ?", [host_id])?.require(List[Host])?
  fail "missing collection host" if hosts.len() != 1
  collection.interval(hosts[0].collection)
}

proc finalize_one(db: SqliteDb, tally: SqliteDb?, item: PendingHour) -> Result[Unit, Error] {
  let start = item.hour_ms
  fail "invalid hour bucket" if start < 0 or start > 9007199254740991 or start % 3600000 != 0
  let minutes = meter.rows(db, tally, "SELECT payload FROM rollups WHERE host_id = ? AND resolution = '1m' AND bucket_ms >= ? AND bucket_ms < ?", [item.host_id, start, start + 3600000])?.require(List[StoredMinute])?
  let interval = sample_interval(db, item.host_id, tally)?
  let combined = hour.combine([row.payload for row in minutes], start, interval)?
  if let value = combined {
    let partial = if value.partial { 1 } else { 0 }
    let _ = meter.execute(db, tally, UPSERT, [item.host_id, "1h", start, value.coverage_ms, partial, value.payload])?
  } else {
    let _ = meter.execute(db, tally, "DELETE FROM rollups WHERE host_id = ? AND resolution = '1h' AND bucket_ms = ?", [item.host_id, start])?
  }
  let _ = meter.execute(db, tally, "DELETE FROM rollup_pending_hours WHERE host_id = ? AND hour_ms = ?", [item.host_id, start])?
  Ok(())
}

proc pending_hours(db: SqliteDb, host_id: Str?, tally: SqliteDb?) -> Result[List[PendingHour], Error] {
  let rows = if let host = host_id {
    meter.rows(db, tally, "SELECT host_id, hour_ms FROM rollup_pending_hours WHERE host_id = ?", [host])?
  } else {
    meter.rows(db, tally, "SELECT host_id, hour_ms FROM rollup_pending_hours LIMIT ?", [1000])?
  }
  rows.require(List[PendingHour])
}

## Drain a host's queue for a history read, or one bounded maintenance pass for all hosts.
export proc finalize_hours(db: SqliteDb, host_id: Str?, tally: SqliteDb? = null) -> Result[Int, Error] {
  fail "hour finalization requires a transaction" unless db.in_transaction()
  let pending = pending_hours(db, host_id, tally)?
  for item in pending {
    finalize_one(db, tally, item)?
  }
  Ok(pending.len())
}

## Finalize pending hours one host-hour transaction at a time so one failure keeps the others.
export proc finalize_hours_isolated(db: SqliteDb, host_id: Str?, tally: SqliteDb? = null) -> Result[Finalization, Error] {
  fail "isolated hour finalization requires no transaction" if db.in_transaction()
  let pending = pending_hours(db, host_id, tally)?
  var processed = 0
  var failure: Str? = null
  for item in pending {
    db.begin(mode: .Immediate)
    match finalize_one(db, tally, item) {
      Ok(_) => {
        db.commit()
        processed += 1
      }
      Err(problem) => {
        db.rollback()
        if failure == null { failure = problem.message }
      }
    }
  }
  Ok(Finalization(processed:, failure:))
}

## Rebuilds minute buckets and schedules hours in the caller's transaction.
export proc rebuild(db: SqliteDb, host_id: Str, minutes: List[Int], tally: SqliteDb? = null) -> Result[Unit, Error] {
  fail "rollup rebuild requires a transaction" unless db.in_transaction()
  let interval = sample_interval(db, host_id, tally)?
  for bucket in minutes |> unique-by . |> sort() {
    fail "invalid minute bucket" if bucket < 0 or bucket % 60000 != 0
    minute(db, host_id, bucket, interval, tally)
    let hour = bucket / 3600000 * 3600000
    let _ = meter.execute(db, tally, "INSERT OR IGNORE INTO rollup_pending_hours (host_id, hour_ms) VALUES (?, ?)", [host_id, hour])?
  }
}
